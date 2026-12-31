# frozen_string_literal: true

require_relative 'submission_state'
require_relative 'matched_outputs'

module Branching
  # Wrap a branched signer's database update in this transaction. The block
  # must save only database changes and defer jobs, webhooks and other external
  # effects until this method returns successfully. Every writer must use the
  # same submission-row lock before branching can be enabled for signing.
  module RouteLock
    FIELD_CONFIG_KEYS = %w[default_value readonly required preferences validation].freeze

    module_function

    def with_submitter(submitter_id, edited_field_ids: [], after_validation: nil, allow_field_config_changes: false,
                       &)
      submission_id = Submitter.where(id: submitter_id).pick(:submission_id)
      raise InvalidRoute, 'Signer is unavailable' unless submission_id

      Submission.transaction do
        update_locked_submission!(submission_id, submitter_id, edited_field_ids:, after_validation:,
                                                               allow_field_config_changes:, &)
      end
    end

    def update_locked_submission!(submission_id, submitter_id, edited_field_ids:, after_validation:,
                                  allow_field_config_changes:)
      submission = Submission.lock.find(submission_id)
      submitter = submission.submitters.lock.find(submitter_id)
      raise InvalidRoute, 'Branching is not configured' if submission.template_page_branching.nil?
      raise InvalidRoute, 'Signer has already completed' if submitter.completed_at?
      raise InvalidRoute, 'Submission has already completed' if submission.completed_at?

      locked = submission.branching_locked_route&.deep_dup
      if locked
        assert_matches_lock!(state_for(submission), locked)
      elsif submission.submitters.where.not(completed_at: nil).exists?
        raise InvalidRoute, 'A completed signer has no locked route'
      end

      frozen_data = [submission.template_page_branching, submission.template_schema,
                     submission.template_fields].deep_dup
      result = yield(submitter, submission)
      raise InvalidRoute, 'Save all changes before checking the route' if submitter.changed? || submission.changed?

      submitter.reload
      submission.reload
      current_data = [submission.template_page_branching, submission.template_schema, submission.template_fields]
      fields_unchanged = if allow_field_config_changes
                           field_structure(frozen_data[2]) == field_structure(current_data[2])
                         else
                           frozen_data[2] == current_data[2]
                         end
      unless frozen_data.first(2) == current_data.first(2) && fields_unchanged &&
             locked == submission.branching_locked_route
        raise InvalidRoute, 'The request definition changed during signing'
      end

      state = state_for(submission)
      validate_edited_fields!(submission, submitter, state, edited_field_ids)
      if locked
        assert_matches_lock!(state, locked)
      elsif submitter.completed_at?
        raise InvalidRoute, 'Choose the complete document route before signing' if state['pending_field']

        submission.update!(branching_locked_route: lock_data(state))
      end

      after_validation&.call(submitter, submission, state)
      result
    end
    private_class_method :update_locked_submission!

    def state_for(submission, override_submitter: nil, override_values: nil, documents: nil)
      fields = submission.template_fields
      graph = submission.template_page_branching
      raise InvalidRoute, 'Missing frozen branching fields' unless fields.is_a?(Array) && graph.is_a?(Hash)
      if !override_values.nil? && (!override_submitter || !override_values.is_a?(Hash))
        raise InvalidRoute, 'Signer values must be a map'
      end

      fields_by_id = fields.index_by { |field| field['uuid'] }
      nodes = graph['nodes']
      raise InvalidRoute, 'Missing route nodes' unless nodes.is_a?(Hash)

      owners = nodes.values.filter_map do |node|
        next unless node.is_a?(Hash) && node['type'] == 'choice'

        field = fields_by_id[node['field_uuid']]
        field && field['submitter_uuid']
      end.uniq
      signers = signers_by_role!(submission, override_submitter)
      values_by_role = signer_values_by_role!(owners, signers, override_submitter, override_values)

      documents ||= submission.schema_documents.preload(:blob).to_a
      counts = documents.to_h do |document|
        [document.uuid, document.image? ? 1 : document.metadata.dig('pdf', 'number_of_pages')]
      end
      raise InvalidRoute, 'Document snapshot has duplicate identifiers' unless counts.size == documents.size

      SubmissionState.call(graph:, fields:, documents: counts, values_by_role:,
                           allow_output_overrides: MatchedOutputs.enabled?(submission))
    end

    def signers_by_role!(submission, override_submitter)
      signers = submission.submitters.to_a
      if override_submitter
        unless signers.any? { |item| item.id == override_submitter.id }
          raise InvalidRoute, 'Signer does not belong to the request'
        end

        signers.map! { |item| item.id == override_submitter.id ? override_submitter : item }
      end
      signers.group_by(&:uuid)
    end
    private_class_method :signers_by_role!

    def signer_values_by_role!(owners, signers, override_submitter, override_values)
      owners.each_with_object({}) do |role, values|
        matches = signers.fetch(role, [])
        raise InvalidRoute, 'Multiple signers share an anchor role' if matches.size > 1
        next unless matches.one?

        signer = matches.first
        values[role] = if !override_values.nil? && signer.id == override_submitter.id
                         override_values
                       else
                         signer.values
                       end
      end
    end
    private_class_method :signer_values_by_role!

    # Call while holding the submission row lock for a consistent read.
    def read_state(submission, documents: nil, preloaded_signers: false)
      if preloaded_signers && !submission.association(:submitters).loaded?
        raise ArgumentError, 'Expected signers to be loaded under the submission lock'
      end

      state = state_for(submission, documents:)
      locked = submission.branching_locked_route
      if locked
        assert_matches_lock!(state, locked)
      elsif completed_signer?(submission, preloaded_signers:)
        raise InvalidRoute, 'A completed signer has no locked route'
      end
      state
    end

    def completed_signer?(submission, preloaded_signers:)
      return submission.submitters.any?(&:completed_at?) if preloaded_signers

      submission.submitters.where.not(completed_at: nil).exists?
    end
    private_class_method :completed_signer?

    def lock_data(state)
      data = { 'pages' => state.fetch('pages'), 'choice_ids' => state.fetch('choice_ids') }
      data['output_pages'] = state.fetch('output_pages') if state.key?('output_pages')
      data
    end

    def assert_matches_lock!(state, locked)
      return unless state['pending_field'] || lock_data(state) != locked

      raise InvalidRoute, 'The document route has already been locked'
    end

    def validate_edited_fields!(submission, submitter, state, edited_field_ids)
      raise InvalidRoute, 'Edited fields must be a list' unless edited_field_ids.is_a?(Array)

      fields = submission.template_fields.index_by { |field| field['uuid'] }
      edited_field_ids.each do |id|
        field = fields[id]
        raise InvalidRoute, 'Invalid field' unless field && field['submitter_uuid'] == submitter.uuid
        next if field['areas'].blank? || state['areas_by_field'].key?(id)

        raise InvalidRoute, 'A field is outside the selected document path'
      end
    end
    private_class_method :assert_matches_lock!, :validate_edited_fields!

    def field_structure(fields)
      raise InvalidRoute, 'Missing frozen branching fields' unless fields.is_a?(Array)

      fields.map do |field|
        raise InvalidRoute, 'Invalid field' unless field.is_a?(Hash)

        field.except(*FIELD_CONFIG_KEYS)
      end
    end
    private_class_method :field_structure
  end
end
