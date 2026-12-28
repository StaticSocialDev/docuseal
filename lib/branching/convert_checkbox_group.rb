# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'checkbox_group'

module Branching
  # The field conversion and first branch draft must be one transaction so
  # the template callback can preserve the pre-conversion request snapshots.
  module ConvertCheckboxGroup
    StaleTemplate = Class.new(StandardError)

    module_function

    def revision(template)
      data = %w[fields schema submitters preferences variables_schema page_branching].map do |attribute|
        template.public_send(attribute)
      end
      Digest::SHA256.hexdigest(JSON.generate(data))
    end

    def call(template:, expected_revision:, selections:, name:, required:, draft:, field_id:, option_ids:)
      unless draft.is_a?(Hash) && draft['nodes'].is_a?(Hash) && draft.key?('entry')
        raise InvalidRoute, 'The branching draft is invalid'
      end

      ids = [field_id, *option_ids] if option_ids.is_a?(Array)
      unless ids && selections.is_a?(Array) && ids.size == selections.size + 1 &&
             ids.all? do |id|
               id.is_a?(String) && id.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i)
             end
        raise InvalidRoute, 'Invalid proposed field IDs'
      end

      Template.transaction do
        current = Template.lock.find(template.id)
        raise StaleTemplate, 'The template changed; reload it before combining checkboxes' unless
          expected_revision.is_a?(String) && expected_revision == revision(current)

        refs = [current.schema, current.submitters, current.preferences, current.variables_schema,
                current.page_branching, draft]
        id_queue = ids.dup
        converted = CheckboxGroup.convert(fields: current.fields, selections: selections, name: name,
                                          required: required, references: refs, uuid_generator: -> { id_queue.shift })
        current.update!(fields: converted, page_branching: draft)
        current
      end
    end
  end
end
