# frozen_string_literal: true

require_relative 'invalid_route'

module Branching
  # Project saved answers onto the selected pages without changing storage.
  # The caller must use a route state read under the submission lock.
  module VisibleValues
    module_function

    def call(submission, state, override_submitter: nil)
      fields = submission.template_fields
      areas = state['areas_by_field']
      raise InvalidRoute, 'Missing route fields' unless fields.is_a?(Array) && areas.is_a?(Hash)

      fields_by_id = fields.index_by { |field| field['uuid'] }
      signers = submission.submitters.to_a
      if override_submitter
        raise InvalidRoute, 'Signer does not belong to the request' unless signers.any? do |signer|
          signer.id == override_submitter.id
        end

        signers.map! { |signer| signer.id == override_submitter.id ? override_submitter : signer }
      end
      signers.each_with_object({}) do |signer, values|
        raise InvalidRoute, 'Signer values must be a map' unless signer.values.is_a?(Hash)

        saved_values = signer.values
        saved_values.each do |uuid, value|
          field = fields_by_id[uuid]
          next unless field && field['submitter_uuid'] == signer.uuid
          next if field['areas'].present? && !areas.key?(uuid)

          values[uuid] = value
        end
      end
    end
  end
end
