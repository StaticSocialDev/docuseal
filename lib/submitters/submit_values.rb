# frozen_string_literal: true

require_relative '../branching/route_lock'
require_relative '../branching/cleanup_values'
require_relative '../branching/visible_values'
require_relative '../branching/visible_pages'

module Submitters
  module SubmitValues
    ValidationError = Class.new(StandardError)
    RequiredFieldError = Class.new(StandardError)
    CompletionPending = Class.new(StandardError)

    VARIABLE_REGEXP = /\{\{?(\w+)\}\}?/
    PHONE_REGEXP = /[+\d()\s-]+/
    NONEDITABLE_FIELD_TYPES = %w[stamp heading strikethrough].freeze
    REQUIRED_FIELD_TYPES = %w[payment kba verification].freeze
    CHOICE_FIELD_TYPES = %w[radio multiple select].freeze
    BOOLEAN_VALUES = [true, false].freeze
    MAX_FORMULA_SIZE = 100_000

    STRFTIME_MAP = {
      'hour' => '%-k',
      'minute' => '%M',
      'day' => '%-d',
      'month' => '%-m',
      'year' => '%Y'
    }.freeze

    module_function

    def call(submitter, params, request, validate_required: true)
      unless submitter.submission.template_page_branching.nil?
        return call_branched(submitter, params, request, validate_required:)
      end

      Submissions.update_template_fields!(submitter.submission) if submitter.submission.template_fields.blank?

      unless submitter.submission_events.exists?(event_type: 'start_form')
        SubmissionEvents.create_with_tracking_data(submitter, 'start_form', request)

        WebhookUrls.enqueue_events(submitter, 'form.started')
      end

      update_submitter!(submitter, params, request, validate_required:)

      submitter.submission.save!

      if submitter.completed_at?
        is_last = Submissions.maybe_update_completed_at(submitter.submission)

        ProcessSubmitterCompletionJob.perform_async('submitter_id' => submitter.id, 'is_last' => is_last)
      end

      submitter
    end

    # Side effects are sent only after the route-lock transaction commits.
    def call_branched(submitter, params, request, validate_required: true)
      raise Branching::InvalidRoute, 'Cannot update a branched request inside another transaction' if
        Submission.connection.transaction_open?

      started = false
      is_last = false
      completion_work_id = nil
      cleaned_signer_ids = []
      edited_values = normalized_values(params)
      finalize = lambda do |locked_submitter, submission, state|
        next unless locked_submitter.completed_at?

        is_last = Submissions.maybe_update_completed_at(submission)
        if is_last
          cleaned_signer_ids = Branching::CleanupValues.call(submission, state)
          locked_submitter.reload
          submission.reload
          locked_submitter.association(:submission).target = submission
        end
        completion_work_id = BranchCompletionWork.create!(submitter: locked_submitter, is_last:).id
      end
      current = Branching::RouteLock.with_submitter(
        submitter.id, edited_field_ids: edited_values.keys, after_validation: finalize
      ) do |locked_submitter, submission|
        locked_submitter.association(:submission).target = submission
        authorize_branched_update!(locked_submitter, request)
        anchor_ids = submission.template_page_branching.fetch('nodes').values.filter_map do |node|
          node['field_uuid'] if node['type'] == 'choice'
        end
        locked_submitter.branching_refresh = edited_values.any? do |id, value|
          anchor_ids.include?(id) && locked_submitter.values[id] != value
        end
        update_params = params.dup
        update_params.delete(:completed) if locked_submitter.branching_refresh
        unless locked_submitter.submission_events.exists?(event_type: 'start_form')
          SubmissionEvents.create_with_tracking_data(locked_submitter, 'start_form', request)
          started = true
        end

        update_submitter!(locked_submitter, update_params, request, validate_required:, enqueue_search: false)
        locked_submitter
      end

      run_branched_follow_ups!(current, started:, is_last:, completion_work_id:, cleaned_signer_ids:)
      current
    end

    def run_branched_follow_ups!(current, started:, is_last:, completion_work_id:, cleaned_signer_ids:)
      post_commit_error = nil
      attempt_follow_up = lambda do |&action|
        action.call
      rescue StandardError => e
        raise unless completion_work_id

        post_commit_error ||= e
      end
      attempt_follow_up.call { WebhookUrls.enqueue_events(current, 'form.started') } if started
      attempt_follow_up.call { SearchEntries.enqueue_reindex(current) } if current.completed_at?
      attempt_follow_up.call do
        Submitter.where(id: cleaned_signer_ids - [current.id]).find_each do |signer|
          attempt_follow_up.call { SearchEntries.enqueue_reindex(signer) }
        end
      end

      if current.completed_at?
        begin
          job_id = ProcessSubmitterCompletionJob.perform_async('submitter_id' => current.id, 'is_last' => is_last,
                                                               'branch_completion_work_id' => completion_work_id)
          raise 'Completion job was not queued' if job_id.blank?
        rescue StandardError => e
          if post_commit_error
            Rails.logger.error(
              "Branch completion work #{completion_work_id} enqueue failed: #{e.class}"
            )
          end
          post_commit_error ||= e
        end
      end

      return unless post_commit_error

      Rails.logger.error(
        "Branch completion work #{completion_work_id} post-commit action failed: #{post_commit_error.class}"
      )
      raise CompletionPending, 'Your signature was saved, but processing may be delayed. Please contact the sender.',
            cause: post_commit_error
    end
    private_class_method :run_branched_follow_ups!

    # The controller's earlier checks may have used a stale signer. Recheck
    # while holding the submission lock before recording any values or events.
    def authorize_branched_update!(submitter, request)
      submission = submitter.submission
      requested_slug = request.params[:slug] || request.params[:submit_form_slug]
      user = request.env['warden']&.user

      allowed = (!requested_slug || requested_slug == submitter.slug) &&
                !submitter.declined_at? && !submitter.viewer? &&
                !submission.archived_at? && !submission.completed_at? && !submission.expired? &&
                !submission.template&.archived_at? && !submitter.account.archived_at? &&
                Submitters::AuthorizedForForm.call(submitter, user, request, with_order: true)
      raise Branching::InvalidRoute, 'The signing request is no longer available' unless allowed
    end

    def update_submitter!(submitter, params, request, validate_required: true, enqueue_search: true)
      values = normalized_values(params)

      submitter.values.merge!(values)
      submitter.opened_at ||= Time.current

      assign_completed_attributes(submitter, request, validate_required:) if params[:completed] == 'true'

      ApplicationRecord.transaction do
        reason_field = maybe_set_signature_reason!(values, submitter, params)
        validate_values!(reason_field ? values.except(reason_field['uuid']) : values, submitter, params, request)

        if params[:completed] == 'true'
          validate_invite_submitters!(submitter)
          maybe_invite_via_field(submitter, request)

          SubmissionEvents.create_with_tracking_data(submitter, 'complete_form', request)
        end

        submitter.save!
      end

      SearchEntries.enqueue_reindex(submitter) if enqueue_search && submitter.completed_at?

      submitter
    end

    def assign_completed_attributes(submitter, request, validate_required: true)
      submitter.completed_at = Time.current
      submitter.ip = request.remote_ip
      submitter.ua = request.user_agent
      submitter.timezone = request.params[:timezone] if ActiveSupport::TimeZone[request.params[:timezone].to_s]

      prior_branch_values = submitter.values.deep_dup unless submitter.submission.template_page_branching.nil?
      branch_state = (branch_state_for_completion(submitter) if prior_branch_values)
      if branch_state && branch_state['pending_field']
        raise Branching::InvalidRoute, 'Choose the complete document route before signing'
      end

      submitter.values = merge_default_values(submitter, branch_state:)

      required_field_uuids_acc = Set.new
      condition_values = lambda do
        Branching::VisibleValues.call(submitter.submission, branch_state, override_submitter: submitter) if branch_state
      end

      initial_values = condition_values.call
      initial_formulas = build_formula_values(submitter, submission_values: initial_values, branch_state:)
      submitter.values = maybe_remove_condition_values(
        submitter, formula_values: initial_formulas, condition_values: initial_values, required_field_uuids_acc:
      )

      formula_values = build_formula_values(submitter, submission_values: condition_values.call, branch_state:)

      if formula_values.present?
        submitter.values = submitter.values.merge(formula_values)
        submitter.values = maybe_remove_condition_values(submitter, condition_values: condition_values.call,
                                                                    required_field_uuids_acc:)
      end

      submitter.values = replace_current_date_placeholders(submitter)

      state = finalize_branch_values!(submitter, branch_state, prior_branch_values, required_field_uuids_acc) unless
        submitter.submission.template_page_branching.nil?

      validate_required_fields!(submitter, required_field_uuids_acc, validate_required:)

      validate_branched_signature_values!(submitter, state) if state

      submitter
    end

    def validate_required_fields!(submitter, required_field_uuids_acc, validate_required:)
      required_field_uuids_acc.each do |uuid|
        next if submitter.values[uuid].present?

        if validate_required || submitter.submission.fields_uuid_index.dig(uuid, 'type').in?(REQUIRED_FIELD_TYPES)
          raise RequiredFieldError, uuid
        end

        Rollbar.warning("Required field #{submitter.id}: #{uuid}") if defined?(Rollbar)
      end
    end
    private_class_method :validate_required_fields!

    def finalize_branch_values!(submitter, branch_state, prior_branch_values, required_field_uuids_acc)
      selected_values = Branching::VisibleValues.call(submitter.submission, branch_state,
                                                      override_submitter: submitter)
      Branching::VisiblePages.assert_documents_match!(submitter.submission, branch_state, selected_values)
      state = Branching::RouteLock.state_for(submitter.submission, override_submitter: submitter)
      raise Branching::InvalidRoute, 'Choose the complete document route before signing' if state['pending_field']

      required_field_uuids_acc.delete_if do |uuid|
        field = submitter.submission.fields_uuid_index[uuid]
        field && field['areas'].present? && !state['areas_by_field'].key?(uuid)
      end
      restore_inactive_branch_values!(submitter, state, prior_branch_values)
      selected_values = Branching::VisibleValues.call(submitter.submission, state, override_submitter: submitter)
      Branching::VisiblePages.assert_documents_match!(submitter.submission, state, selected_values)
      state
    end
    private_class_method :finalize_branch_values!

    # Resolve defaulted choice anchors before applying page-specific defaults,
    # so an excluded verification or stamp field cannot affect this route.
    def branch_state_for_completion(submitter)
      submission = submitter.submission
      anchor_ids = submission.template_page_branching.fetch('nodes').values.filter_map do |node|
        node['field_uuid'] if node['type'] == 'choice'
      end
      defaults = submission.template_fields.each_with_object({}) do |field, values|
        next unless anchor_ids.include?(field['uuid']) && field['submitter_uuid'] == submitter.uuid
        next if field['default_value'].blank?

        values[field['uuid']] =
          template_default_value_for_submitter(field['default_value'], submitter, field:, with_time: true)
      end
      Branching::RouteLock.state_for(submission, override_submitter: submitter,
                                                 override_values: defaults.compact_blank.merge(submitter.values))
    end

    # Native conditional cleanup runs at each signature. Keep answers on
    # excluded pages until the entire branched request completes, when the
    # route-aware cleanup removes them for all signers together.
    def restore_inactive_branch_values!(submitter, state, prior_values)
      fields = submitter.submission.fields_uuid_index
      prior_values.each do |uuid, value|
        field = fields[uuid]
        next unless field && field['submitter_uuid'] == submitter.uuid && field['areas'].present?
        next if state['areas_by_field'].key?(uuid)

        submitter.values[uuid] = value
      end
    end

    # A nonempty string alone is not a signature. The PDF generator reads the
    # signer's own attachment, so validate that same image before completion.
    def validate_branched_signature_values!(submitter, state)
      submitter.submission.template_fields.each do |field|
        next unless field['submitter_uuid'] == submitter.uuid && field['type'].in?(%w[signature initials])
        next unless state['areas_by_field'].key?(field['uuid'])

        value = submitter.values[field['uuid']]
        next if value.blank?
        raise RequiredFieldError, field['uuid'] unless value.is_a?(String)

        attachment = submitter.attachments_attachments.includes(:blob).find_by(uuid: value)
        raise RequiredFieldError, field['uuid'] unless attachment && attachment.blob.byte_size.positive?

        begin
          image = ImageUtils.load_vips(attachment.blob.download, content_type: attachment.blob.content_type,
                                                                 autorot: true)
          image.avg # Force decoding now, before the signature is committed.
        rescue ImageUtils::UnsupportedFormat, Vips::Error
          raise RequiredFieldError, field['uuid']
        end
      end
    end

    def maybe_set_signature_reason!(values, submitter, params)
      return if params[:with_reason].blank?

      reason_field_uuid = params[:with_reason]
      signature_field_uuid = values.except(reason_field_uuid).keys.first

      signature_field = submitter.submission.template_fields.find do |e|
        e['uuid'] == signature_field_uuid && e['submitter_uuid'] == submitter.uuid
      end

      reason_field = submitter.submission.template_fields.find do |e|
        e['uuid'] == reason_field_uuid
      end

      if reason_field
        if reason_field.dig('preferences', 'signature_field_uuid') != signature_field['uuid']
          raise ValidationError, 'Invalid field'
        end
      else
        reason_field = { 'type' => 'text',
                         'uuid' => reason_field_uuid,
                         'name' => I18n.t(:reason),
                         'readonly' => true,
                         'preferences' => { 'signature_field_uuid' => signature_field['uuid'] },
                         'submitter_uuid' => submitter.uuid }

        submitter.submission.template_fields.insert(submitter.submission.template_fields.index(signature_field) + 1,
                                                    reason_field)
      end

      signature_field['preferences'] ||= {}
      signature_field['preferences']['reason_field_uuid'] = reason_field_uuid

      submitter.submission.save!

      reason_field
    end

    def normalized_values(params)
      params.fetch(:values, {}).to_unsafe_h.transform_values do |v|
        if params[:cast_boolean] == 'true'
          v == 'true'
        elsif params[:cast_number] == 'true'
          if v == ''
            nil
          else
            (v.to_f % 1).zero? ? v.to_i : v.to_f
          end
        elsif params[:normalize_phone] == 'true'
          v.to_s.gsub(/[^0-9+]/, '')
        else
          v.is_a?(Array) ? v.compact_blank : v
        end
      end
    end

    def validate_values!(values, submitter, params, request)
      values.each do |key, value|
        field = submitter.submission.template_fields.find { |e| e['uuid'] == key }

        validate_value!(value, field, params, submitter, request)
      end
    end

    def merge_default_values(submitter, with_verification: true, branch_state: nil)
      default_values = submitter.submission.template_fields.each_with_object({}) do |field, acc|
        next if field['submitter_uuid'] != submitter.uuid
        next if branch_state && field['areas'].present? && !branch_state['areas_by_field'].key?(field['uuid'])

        if field['type'] == 'stamp'
          acc[field['uuid']] ||=
            Submitters::CreateStampAttachment.build_attachment(
              submitter,
              with_logo: field.dig('preferences', 'with_logo') != false
            ).uuid

          next
        end

        if field['type'] == 'verification' && with_verification
          acc[field['uuid']] =
            if submitter.submission_events.exists?(event_type: :complete_verification)
              I18n.t(:verified, locale: :en)
            elsif field['required']
              raise ValidationError, 'ID Not Verified'
            end

          next
        end

        value = field['default_value']

        next if value.blank?

        acc[field['uuid']] = template_default_value_for_submitter(value, submitter, field:, with_time: true)
      end

      default_values.compact_blank.merge(submitter.values)
    end

    def build_formula_values(submitter, submission_values: nil, branch_state: nil)
      submission = submitter.submission

      computed_values = (submission.template_fields || submission.template.fields).each_with_object({}) do |field, acc|
        next if field['submitter_uuid'] != submitter.uuid
        next if field['type'] == 'payment'
        next if branch_state && field['areas'].present? && !branch_state['areas_by_field'].key?(field['uuid'])

        formula = field.dig('preferences', 'formula')

        next if formula.blank?

        submission_values ||=
          if submitter.submission.template_submitters.size > 1
            merge_submitters_values(submitter)
          else
            submitter.values
          end

        values = submission_values.merge(acc.compact_blank)

        acc[field['uuid']] =
          if field['type'] == 'text'
            eval_text_formula_value(formula, values, submitter.submission)
          else
            normalized_formula = normalize_formula(formula, submitter.submission, submission_values:, branch_state:)

            if field['type'] == 'date'
              calculate_date_formula_value(normalized_formula, values, submitter.submission)
            else
              calculate_formula_value(normalized_formula, values, submitter.submission)
            end
          end
      end

      computed_values.compact_blank
    end

    def normalize_formula(formula, submission, depth: 0, submission_values: nil, branch_state: nil)
      raise ValidationError, 'Formula infinite loop' if depth > 10

      normalized_formula =
        formula.gsub(/{{(.*?)}}/) do |match|
          uuid = Regexp.last_match(1)
          referenced_field = submission.fields_uuid_index[uuid]

          if branch_state && referenced_field && referenced_field['areas'].present? &&
             !branch_state['areas_by_field'].key?(uuid)
            '0'
          elsif (nested_formula = referenced_field&.dig('preferences', 'formula').presence)
            if check_field_conditions(submission_values, referenced_field, submission.fields_uuid_index)
              "(#{normalize_formula(nested_formula, submission, depth: depth + 1, submission_values:, branch_state:)})"
            else
              '0'
            end
          else
            match
          end
        end

      raise ValidationError, 'Formula is too long' if normalized_formula.size > MAX_FORMULA_SIZE

      normalized_formula
    end

    def calculate_formula_value(_formula, _values, _submission)
      0
    end

    def calculate_date_formula_value(_formula, _values, _submission)
      nil
    end

    def eval_text_formula_value(_formula, _values, _submission)
      ''
    end

    def replace_current_date_placeholders(submitter)
      submitter.values.each_with_object({}) do |(uuid, v), acc|
        acc[uuid] =
          if v == '{{date}}'
            field = submitter.submission.fields_uuid_index[uuid]

            TimeUtils.current_date_value(field&.dig('preferences', 'format'), submitter.account.timezone)
          else
            v
          end
      end
    end

    def template_default_value_for_submitter(value, submitter, with_time: false, field: nil)
      return if value.blank?
      return if submitter.blank?

      role = submitter.submission.template_submitters.find { |e| e['uuid'] == submitter.uuid }['name']

      replace_default_variables(value,
                                submitter.attributes.merge('role' => role),
                                submitter.submission,
                                with_time:,
                                field:)
    end

    def maybe_remove_condition_values(submitter, formula_values: {}, required_field_uuids_acc: nil,
                                      condition_values: nil)
      submission = submitter.submission

      submitters_values = if condition_values
                            formula_values.merge(condition_values)
                          elsif formula_values.present?
                            formula_values.merge(merge_submitters_values(submitter))
                          end
      has_other_submitters = submission.template_submitters.size > 1

      has_document_conditions = submission_has_document_conditions?(submission)

      attachments_index =
        if has_document_conditions
          submitters_values ||= merge_submitters_values(submitter)

          Submissions.filtered_conditions_schema(submission, values: submitters_values)
                     .index_by { |i| i['attachment_uuid'] }
        end

      submission.template_fields.each do |field|
        next if field['submitter_uuid'] != submitter.uuid

        required_field_uuids_acc.add(field['uuid']) if required_field_uuids_acc && required_editable_field?(field)

        if has_document_conditions && !check_field_areas_attachments(field, attachments_index)
          delete_field_value!(field, submitter, submitters_values, required_field_uuids_acc)
        end

        if has_other_submitters && !submitters_values &&
           field_conditions_other_submitter?(submitter, field, submission.fields_uuid_index)
          submitters_values = merge_submitters_values(submitter)
        end

        unless check_field_conditions(submitters_values || submitter.values, field, submission.fields_uuid_index)
          delete_field_value!(field, submitter, submitters_values, required_field_uuids_acc)
        end
      end

      submitter.values
    end

    def delete_field_value!(field, submitter, submitters_values = nil, required_field_uuids_acc = nil)
      submitter.values.delete(field['uuid'])
      submitters_values&.delete(field['uuid'])
      required_field_uuids_acc&.delete(field['uuid'])
    end

    def submission_has_document_conditions?(submission)
      (submission.template_schema || submission.template.schema).any? { |e| e['conditions'].present? }
    end

    def required_editable_field?(field)
      return false if NONEDITABLE_FIELD_TYPES.include?(field['type'])

      field['required'].present? && field['readonly'].blank?
    end

    def check_field_areas_attachments(field, attachments_index)
      return true if field['areas'].blank?

      field['areas'].any? { |area| attachments_index[area['attachment_uuid']] }
    end

    def merge_submitters_values(submitter)
      submitter.submission.submitters
               .reject { |sub| sub.uuid == submitter.uuid }
               .reduce({}) { |acc, sub| acc.merge(sub.values) }
               .merge(submitter.values)
    end

    def field_conditions_other_submitter?(submitter, field, fields_uuid_index)
      return false if field['conditions'].blank?

      field['conditions'].to_a.any? do |c|
        fields_uuid_index.dig(c['field_uuid'], 'submitter_uuid') != submitter.uuid
      end
    end

    def check_field_conditions(submitter_values, field, fields_uuid_index)
      return true if field['conditions'].blank?

      field['conditions'].each_with_object([]) do |c, acc|
        if c['operation'] == 'or'
          acc.push(acc.pop || check_field_condition(c, submitter_values, fields_uuid_index))
        else
          acc.push(check_field_condition(c, submitter_values, fields_uuid_index))
        end
      end.exclude?(false)
    end

    # rubocop:disable-next Metrics
    def check_field_condition(condition, submitter_values, fields_uuid_index)
      value = submitter_values[condition['field_uuid']]
      field = fields_uuid_index[condition['field_uuid']]

      case condition['action']
      when 'empty', 'unchecked'
        value.blank?
      when 'not_empty', 'checked'
        value.present?
      when ->(action) { action == 'equal' && field&.dig('type') == 'number' }
        return false if value.blank? || condition['value'].blank?

        (value.to_f - condition['value'].to_f).abs < Float::EPSILON
      when ->(action) { action == 'not_equal' && field&.dig('type') == 'number' }
        return false if value.blank? || condition['value'].blank?

        (value.to_f - condition['value'].to_f).abs > Float::EPSILON
      when 'greater_than'
        return false if field.nil? || value.blank? || condition['value'].blank?

        value.to_f > condition['value'].to_f
      when 'less_than'
        return false if field.nil? || value.blank? || condition['value'].blank?

        value.to_f < condition['value'].to_f
      when 'equal', 'contains'
        return true unless field

        values = Array.wrap(value)

        return values.include?(condition['value']) unless field['options']

        option = field['options'].find { |o| o['uuid'] == condition['value'] }

        return false unless option

        values.include?(option['value'].presence || "#{I18n.t('option')} #{field['options'].index(option) + 1}")
      when 'not_equal', 'does_not_contain'
        return true unless field
        return false unless field['options']

        option = field['options'].find { |o| o['uuid'] == condition['value'] }

        return false unless option

        values = Array.wrap(value)

        values.exclude?(option['value'].presence || "#{I18n.t('option')} #{field['options'].index(option) + 1}")
      else
        true
      end
    end

    def replace_default_variables(value, attrs, submission, with_time: false, field: nil)
      return value if value.in?([true, false]) || value.is_a?(Numeric) || value.is_a?(Array)
      return if value.blank?

      value.to_s.gsub(VARIABLE_REGEXP) do |e|
        case key = ::Regexp.last_match(1)
        when 'id'
          attrs['submission_id']
        when 'time'
          if with_time
            I18n.l(Time.current.in_time_zone(submission.account.timezone),
                   format: :long, locale: submission.account.locale)
          else
            e
          end
        when 'hour', 'minute', 'day', 'month', 'year'
          with_time ? Time.current.in_time_zone(submission.account.timezone).strftime(STRFTIME_MAP[key]) : e
        when 'date'
          with_time ? TimeUtils.current_date_value(field&.dig('preferences', 'format'), submission.account.timezone) : e
        when 'role', 'email', 'phone', 'name'
          attrs[key] || e
        else
          e
        end
      end
    end

    def maybe_invite_via_field(submitter, request)
      submission = submitter.submission

      is_invited = false

      submission.template_submitters.each do |s|
        field_uuid = s['invite_via_field_uuid']

        next if field_uuid.blank?

        field = submission.template_fields.find { |e| e['uuid'] == field_uuid }

        next unless field
        next unless field['submitter_uuid'] == submitter.uuid

        next if submission.submitters.exists?(uuid: s['uuid'])

        value = submitter.values[field_uuid]

        next if value.blank?

        if value.include?('@')
          email = Submissions.normalize_email(value)
        elsif value.match?(PHONE_REGEXP)
          phone = value.gsub(/[^+\d]/, '')
        end

        next if email.blank? && phone.blank?

        submission.submitters.create!(uuid: s['uuid'], email:, phone:, account_id: submitter.account_id)

        SubmissionEvents.create_with_tracking_data(submitter, 'invite_party', request, { uuid: s['uuid'] })

        is_invited = true
      end

      submission.update!(submitters_order: :preserved) if is_invited

      submitter
    end

    def validate_value!(value, field, _params, submitter, _request)
      raise ValidationError, 'Missing field' unless field
      raise ValidationError, 'Invalid field' if field['submitter_uuid'] != submitter.uuid

      if field['readonly'] == true
        Rollbar.warning("Readonly field #{submitter.id}: #{field['uuid']}") if defined?(Rollbar)

        raise ValidationError, 'Read-only field'
      end

      raise ValidationError, 'Value is invalid' if field['type'] == 'checkbox' && !value.in?(BOOLEAN_VALUES)

      validate_choice_value!(value, field, submitter) if field['type'].in?(CHOICE_FIELD_TYPES)

      true
    end

    def validate_choice_value!(value, field, submitter)
      return if value.blank?

      raise ValidationError, 'Value is invalid' unless value.is_a?(field['type'] == 'multiple' ? Array : String)

      option_names = field['options'].to_a.map.with_index do |option, index|
        option['value'].presence ||
          "#{I18n.t('option', locale: submitter.metadata.fetch('lang', submitter.account.locale))} #{index + 1}"
      end

      raise ValidationError, 'Value is invalid' unless Array.wrap(value).all? { |item| option_names.include?(item) }
    end

    def validate_invite_submitters!(submitter)
      submission = submitter.submission

      is_pending_invite = (submission.template_submitters || submission.template.submitters).any? do |s|
        s['invite_by_uuid'] == submitter.uuid && submission.submitters.none? { |e| e.uuid == s['uuid'] }
      end

      raise ValidationError, 'Invite required' if is_pending_invite
    end
  end
end
