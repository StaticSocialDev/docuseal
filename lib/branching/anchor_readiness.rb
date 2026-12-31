# frozen_string_literal: true

require_relative 'route'
require_relative 'option_identity'
require_relative 'matched_outputs'

module Branching
  # A branched route must be resolvable before the first signer completes.
  # Run after all recipients and their prefilled values have been created,
  # inside the same transaction and before any invitation is sent.
  module AnchorReadiness
    MAX_RESOLUTIONS = 512

    module_function

    def call(submission)
      return if submission.template_page_branching.nil?

      fields = submission.template_fields
      documents = submission.schema_documents.preload(:blob).to_a
      counts = documents.to_h do |document|
        [document.uuid, document.image? ? 1 : document.metadata.dig('pdf', 'number_of_pages')]
      end
      route = Route.new(submission.template_page_branching, fields:, documents: counts,
                                                            allow_output_overrides: MatchedOutputs.enabled?(submission))
      fields_by_id = fields.index_by { |field| field['uuid'] }
      signers_by_role = submission.submitters.to_a.group_by(&:uuid)
      # A pre-completed recipient means the route must already be fixed, even
      # when the next recipient has just become eligible to edit their field.
      route_must_lock = submission.submitters.any?(&:completed_at?)
      pending = [{}]
      fixed_defaults = Hash.new { |hash, signer| hash[signer] = {} }
      resolutions = 0

      until pending.empty?
        resolutions += 1
        raise InvalidRoute, 'There are too many route combinations to check' if resolutions > MAX_RESOLUTIONS

        answers = pending.pop
        field_id = route.resolve(answers)['pending_field']
        next unless field_id

        field = fields_by_id.fetch(field_id)
        signer = anchor_signer!(field, signers_by_role)
        editable = !signer.viewer? && field['readonly'] != true
        available_now = !submission.submitters_order_preserved? || Submitters.current_submitter_order?(signer)
        values = anchor_values(submission, signer, field, field_id, fixed_defaults,
                               can_change: !route_must_lock && editable && available_now)
        selected = OptionIdentity.from_label(field, values[field_id], fallback_word: 'Option')

        enqueue_answers!(pending, answers, field_id, field, selected,
                         route_must_lock:, editable:, available_now:)
      end
      # Save only after every reachable route has passed. Callers perform the
      # readiness check inside the request's existing transaction.
      fixed_defaults.each do |signer, values|
        signer.update!(values: signer.values.merge(values)) if values.any?
      end
      true
    end

    # Accessible prefills can change before signing; fixed values cannot.
    def enqueue_answers!(pending, answers, field_id, field, selected, route_must_lock:, editable:, available_now:)
      if selected && (route_must_lock || !editable || !available_now)
        pending << answers.merge(field_id => selected)
        return
      end

      unless editable
        raise InvalidRoute,
              'A branching question is view-only or read-only; assign an editable signer or prefill its answer'
      end
      unless available_now
        raise InvalidRoute,
              'A branching question belongs to a later signer; put its signer first or prefill its answer'
      end

      field['options'].each { |option| pending << answers.merge(field_id => option.fetch('uuid')) }
    end
    private_class_method :enqueue_answers!

    def anchor_signer!(field, signers_by_role)
      signers = signers_by_role.fetch(field['submitter_uuid'], [])
      raise InvalidRoute, 'Assign a recipient to each branching question before sending' unless signers.one?

      signer = signers.first
      raise InvalidRoute, 'Signer answers must be a map' unless signer.values.is_a?(Hash)
      unless field['options'].all? do |option|
        option['value'].is_a?(String) && !option['value'].match?(/\A[[:space:]]*\z/)
      end
        raise InvalidRoute, 'Branching options need explicit labels'
      end

      signer
    end
    private_class_method :anchor_signer!

    def anchor_values(submission, signer, field, field_id, fixed_defaults, can_change:)
      values = signer.values.merge(fixed_defaults[signer])
      return values if values.key?(field_id) || can_change || field['default_value'].blank?

      # A fixed anchor's default must be resolved before the first signature.
      signer.association(:submission).target = submission
      default = Submitters::SubmitValues.template_default_value_for_submitter(
        field['default_value'], signer, field:, with_time: true
      )
      fixed_defaults[signer][field_id] = default if default.present?
      signer.values.merge(fixed_defaults[signer])
    end
    private_class_method :anchor_values
  end
end
