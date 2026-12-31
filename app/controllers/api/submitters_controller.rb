# frozen_string_literal: true

require_relative '../../../lib/branching/route_lock'
require_relative '../../../lib/branching/cleanup_values'
require_relative '../../../lib/branching/anchor_readiness'

module Api
  class SubmittersController < ApiBaseController
    load_and_authorize_resource :submitter

    before_action :maybe_return_submitter_error, only: :update

    def index
      submitters = Submitters.search(current_user, @submitters, params[:q])

      submitters = filter_submitters(submitters, params)

      submitters = paginate(
        submitters.preload(:template, :submission, :submission_events,
                           documents_attachments: :blob, attachments_attachments: :blob)
      )

      expires_at = Accounts.link_expires_at(current_account)

      render json: {
        data: submitters.map do |s|
                Submitters::SerializeForApi.call(s, with_template: true, with_events: true, params:, expires_at:)
              end,
        pagination: {
          count: submitters.size,
          next: submitters.last&.id,
          prev: submitters.first&.id
        }
      }
    end

    def show
      Submissions::EnsureResultGenerated.call(@submitter) if @submitter.completed_at?

      render json: Submitters::SerializeForApi.call(@submitter, with_template: true, with_events: true, params:)
    end

    def update
      submission = @submitter.submission
      return update_branched unless submission.template_page_branching.nil?

      # Keep the original update atomic: a rejected API request must not save
      # a snapshot. Remember the fields used for normalization so that a
      # concurrent template edit or branch conversion cannot replace them.
      snapshot_source = snapshot_source_for(submission)
      role = submission.template_submitters.find { |e| e['uuid'] == @submitter.uuid }['name']

      normalized_params, new_attachments = Submissions::NormalizeParamUtils.normalize_submitter_params!(
        submitter_params.merge(role:),
        @submitter.template || Template.new(submitters: submission.template_submitters, account: @submitter.account),
        for_submitter: @submitter,
        purpose: :api
      )

      Submissions::CreateFromSubmitters.maybe_set_template_fields(submission, [normalized_params],
                                                                  default_submitter_uuid: @submitter.uuid)

      assign_submitter_attrs(@submitter, normalized_params)

      save_unbranched_update!(submission, snapshot_source, new_attachments)

      if @submitter.completed_at?
        is_last = Submissions.maybe_update_completed_at(@submitter.submission)

        ProcessSubmitterCompletionJob.perform_async('submitter_id' => @submitter.id, 'is_last' => is_last)
      elsif normalized_params[:send_email] || normalized_params[:send_sms]
        Submitters.send_signature_requests([@submitter])
      end

      SearchEntries.enqueue_reindex(@submitter)

      render json: Submitters::SerializeForApi.call(@submitter, with_template: false, with_urls: true,
                                                                with_events: false, params:)
    rescue Submitters::NormalizeValues::BaseError, Submitters::SubmitValues::ValidationError,
           DownloadUtils::UnableToDownload => e
      Rollbar.warning(e) if defined?(Rollbar)

      render json: { error: e.message }, status: :unprocessable_content
    end

    def submitter_params
      submitter_params = params.key?(:submitter) ? params.require(:submitter) : params

      submitter_params.permit(
        :send_email, :send_sms, :reply_to, :completed_redirect_url, :uuid, :name, :email, :role,
        :completed, :phone, :application_key, :external_id, :go_to_last, :require_phone_2fa, :require_email_2fa,
        { metadata: {}, values: {}, readonly_fields: [], message: %i[subject body],
          fields: [[:name, :uuid, :default_value, :value, :required,
                    :readonly, :validation_pattern, :invalid_message,
                    { default_value: [], value: [], preferences: {} }]] }
      )
    end

    private

    def snapshot_source_for(submission)
      return unless submission.template_id? && (submission.template_fields.blank? || submission.template_schema.nil?)

      {
        fields: (submission.template_fields || submission.template.fields).deep_dup,
        schema: (submission.template_schema || submission.template.schema).deep_dup,
        variables_schema: (submission.variables_schema || submission.template.variables_schema)&.deep_dup,
        submitters: submission.template_submitters.deep_dup
      }
    end

    def validate_snapshot!(submission, snapshot_source)
      current = Submission.lock.find(submission.id)
      current_template = current.template
      unchanged = (current.template_fields || current_template.fields) == snapshot_source[:fields] &&
                  (current.template_schema || current_template.schema) == snapshot_source[:schema] &&
                  (current.variables_schema || current_template.variables_schema) ==
                  snapshot_source[:variables_schema] &&
                  current.template_submitters == snapshot_source[:submitters]
      raise Submitters::SubmitValues::ValidationError, 'Request fields changed; retry the update' unless unchanged
    end

    def save_unbranched_update!(submission, snapshot_source, new_attachments)
      ApplicationRecord.transaction do
        validate_snapshot!(submission, snapshot_source) if snapshot_source

        Submissions::NormalizeParamUtils.save_default_value_attachments!(new_attachments, [@submitter])

        @submitter.save!

        @submitter.submission.save!

        if @submitter.completed_at?
          Submitters::SubmitValues.maybe_invite_via_field(@submitter, request)
          SubmissionEvents.create_with_tracking_data(@submitter, 'api_complete_form', request)
        end
      end
    end

    def maybe_return_submitter_error
      if @submitter.completed_at? || @submitter.submission.completed_at?
        return render json: { error: 'Submitter has already completed the submission.' }, status: :unprocessable_content
      end

      return unless @submitter.declined_at?

      render json: { error: 'Submitter has already declined the submission.' }, status: :unprocessable_content
    end

    def update_branched
      source_fields = @submitter.submission.template_fields.deep_dup
      role = @submitter.submission.template_submitters.find { |item| item['uuid'] == @submitter.uuid }
      raise Branching::InvalidRoute, 'Recipient role is unavailable' unless role

      normalized, attachments = Submissions::NormalizeParamUtils.normalize_submitter_params!(
        submitter_params.merge(role: role['name']),
        @submitter.template || Template.new(
          submitters: @submitter.submission.template_submitters, account: @submitter.account
        ),
        for_submitter: @submitter, purpose: :api
      )

      completion_work_id = nil
      cleaned_signer_ids = []
      is_last = false
      finalize = lambda do |signer, submission, state|
        next unless signer.completed_at?

        is_last = Submissions.maybe_update_completed_at(submission)
        if is_last
          cleaned_signer_ids = Branching::CleanupValues.call(submission, state)
          signer.reload
          submission.reload
          signer.association(:submission).target = submission
        end
        completion_work_id = BranchCompletionWork.create!(submitter: signer, is_last: is_last).id
      end

      @submitter = Branching::RouteLock.with_submitter(
        @submitter.id, after_validation: finalize, allow_field_config_changes: true
      ) do |signer, submission|
        update_branched_signer!(signer, submission, source_fields, normalized, attachments)
        signer
      end

      finish_branched_update!(normalized, completion_work_id, is_last, cleaned_signer_ids)
      render json: Submitters::SerializeForApi.call(@submitter, with_template: false, with_urls: true,
                                                                with_events: false, params:)
    rescue Submitters::SubmitValues::CompletionPending => e
      render json: { error: e.message }, status: :internal_server_error
    rescue Branching::InvalidRoute, Submitters::SubmitValues::RequiredFieldError => e
      render json: { error: e.message }, status: :unprocessable_content
    end

    def update_branched_signer!(signer, submission, source_fields, normalized, attachments)
      signer.association(:submission).target = submission
      authorize!(:update, signer)
      raise Branching::InvalidRoute, 'Recipient has already declined' if signer.declined_at?
      unless submission.template_fields == source_fields
        raise Branching::InvalidRoute,
              'Request fields changed; retry the update'
      end
      if normalized[:completed] && !Submitters::AuthorizedForForm.pass_submitters_order?(signer)
        raise Branching::InvalidRoute, 'The previous signer must complete first'
      end

      Submissions::CreateFromSubmitters.maybe_set_template_fields(submission, [normalized],
                                                                  default_submitter_uuid: signer.uuid)
      assign_submitter_attrs(signer, normalized, branch_completion: true)
      Submissions::NormalizeParamUtils.save_default_value_attachments!(attachments, [signer])
      signer.save!
      submission.save!
      submission.submitters.reload
      Branching::AnchorReadiness.call(submission) unless submission.branching_locked_route
      return unless signer.completed_at?

      Submitters::SubmitValues.maybe_invite_via_field(signer, request)
      SubmissionEvents.create_with_tracking_data(signer, 'api_complete_form', request)
    end

    def finish_branched_update!(normalized, completion_work_id, is_last, cleaned_signer_ids)
      if @submitter.completed_at?
        begin
          job_id = ProcessSubmitterCompletionJob.perform_async('submitter_id' => @submitter.id, 'is_last' => is_last,
                                                               'branch_completion_work_id' => completion_work_id)
          raise 'Completion job was not queued' if job_id.blank?
        rescue StandardError => e
          Rails.logger.error("Branch completion work #{completion_work_id} could not be queued: #{e.class}")
          raise Submitters::SubmitValues::CompletionPending,
                'Your signature was saved, but processing may be delayed. Please contact the sender.'
        end
      elsif normalized[:send_email] || normalized[:send_sms]
        Submitters.send_signature_requests([@submitter])
      end
      SearchEntries.enqueue_reindex(@submitter)
      Submitter.where(id: cleaned_signer_ids - [@submitter.id]).find_each do |signer|
        SearchEntries.enqueue_reindex(signer)
      end
    end

    def maybe_filter_by_completed_at(submitters, params)
      if params[:completed_after].present?
        submitters = submitters.where(completed_at: Time.zone.parse(params[:completed_after])..)
      end

      if params[:completed_before].present?
        submitters = submitters.where(completed_at: ..Time.zone.parse(params[:completed_before]))
      end

      submitters
    end

    def assign_submitter_attrs(submitter, attrs, branch_completion: false)
      values = attrs[:values]&.to_unsafe_h || {}

      assign_submission_fields(submitter.submission)

      phone_field_uuid = submitter.submission.template_fields.find do |f|
        values[f['uuid']].present? && f['type'] == 'phone'
      end&.dig('uuid')

      submitter.email = Submissions.normalize_email(attrs[:email]) if attrs.key?(:email)
      submitter.name = attrs[:name] if attrs.key?(:name)

      if attrs.key?(:phone)
        submitter.phone = attrs[:phone].to_s.gsub(/[^0-9+]/, '')
      elsif values[phone_field_uuid].present?
        submitter.phone = values[phone_field_uuid].to_s.gsub(/[^0-9+]/, '')
      end

      values = values.except(phone_field_uuid)

      submitter.values = submitter.values.merge(values) if values.present?
      submitter.metadata = attrs[:metadata] if attrs.key?(:metadata)

      if branch_completion && attrs[:completed]
        Submitters::SubmitValues.assign_completed_attributes(submitter, request, validate_required: false)
      else
        maybe_assign_completed_attributes(submitter, attrs)
      end

      assign_external_id(submitter, attrs)
      assign_preferences(submitter, attrs)

      submitter
    end

    def maybe_assign_completed_attributes(submitter, attrs)
      submitter.completed_at = attrs[:completed] ? Time.current : submitter.completed_at

      if attrs[:completed]
        submitter.values = Submitters::SubmitValues.merge_default_values(submitter)
        submitter.values = Submitters::SubmitValues.maybe_remove_condition_values(
          submitter, formula_values: Submitters::SubmitValues.build_formula_values(submitter)
        )

        formula_values = Submitters::SubmitValues.build_formula_values(submitter)

        if formula_values.present?
          submitter.values = submitter.values.merge(formula_values)
          submitter.values = Submitters::SubmitValues.maybe_remove_condition_values(submitter)
        end

        submitter.values = Submitters::SubmitValues.replace_current_date_placeholders(submitter)
      end

      submitter
    end

    def filter_submitters(submitters, params)
      submitters = submitters.where(external_id: params[:application_key]) if params[:application_key].present?
      submitters = submitters.where(external_id: params[:external_id]) if params[:external_id].present?
      submitters = submitters.where(slug: params[:slug]) if params[:slug].present?
      submitters = submitters.where(submission_id: params[:submission_id]) if params[:submission_id].present?
      submitters = filter_submitters_by_template_id(submitters, params) if params[:template_id].present?

      maybe_filter_by_completed_at(submitters, params)
    end

    def filter_submitters_by_template_id(submitters, params)
      return submitters.where(template_id: params[:template_id]) if params[:template_id].is_a?(Array)

      template = Template.find_by(id: params[:template_id])

      return submitters.none if template.nil? || !can?(:read, template)

      if template.account_id == current_user.account_id &&
         params[:completed_after].blank? && params[:completed_before].blank?
        account_id_bind = Submitter.predicate_builder.build_bind_attribute('account_id', current_user.account_id)

        submitters = submitters.unscope(where: :account_id)
                               .where((Submitter.arel_table[:account_id] + 0).eq(account_id_bind))
      end

      submitters.where(template_id: template.id)
    end

    def assign_external_id(submitter, attrs)
      submitter.external_id = attrs[:application_key] if attrs.key?(:application_key)
      submitter.external_id = attrs[:external_id] if attrs.key?(:external_id)

      submitter
    end

    def assign_submission_fields(submission)
      submission.template_fields ||= submission.template.fields
      submission.template_schema ||= submission.template.schema
    end

    def assign_preferences(submitter, attrs)
      submitter_preferences = Submitters.normalize_preferences(submitter.account, current_user, attrs)

      submitter.preferences['default_values'] = attrs[:values].to_unsafe_h if attrs[:values].present?

      if submitter_preferences.key?('send_email')
        submitter.preferences['send_email'] = submitter_preferences['send_email']
      end

      submitter.preferences['send_sms'] = submitter_preferences['send_sms'] if submitter_preferences.key?('send_sms')
      submitter.preferences['reply_to'] = submitter_preferences['reply_to'] if submitter_preferences.key?('reply_to')

      if submitter_preferences.key?('require_phone_2fa')
        submitter.preferences['require_phone_2fa'] = submitter_preferences['require_phone_2fa']
      end

      if submitter_preferences.key?('require_email_2fa')
        submitter.preferences['require_email_2fa'] = submitter_preferences['require_email_2fa']
      end

      if submitter_preferences.key?('go_to_last')
        submitter.preferences['go_to_last'] = submitter_preferences['go_to_last']
      end

      if submitter_preferences.key?('completed_redirect_url')
        submitter.preferences['completed_redirect_url'] = submitter_preferences['completed_redirect_url']
      end

      return unless submitter_preferences.key?('email_message_uuid')

      submitter.preferences['email_message_uuid'] = submitter_preferences['email_message_uuid']

      submitter
    end
  end
end
