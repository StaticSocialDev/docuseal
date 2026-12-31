# frozen_string_literal: true

require 'securerandom'
require_relative 'invalid_route'

module Branching
  # Builds a replacement field in memory. Persisting it safely also requires
  # protecting submissions that still read their fields from the template.
  # Callers must include schema, signer, preference and route references in
  # `references`; this helper cannot discover them by itself.
  module CheckboxGroup
    CHECKBOX_KEYS = %w[uuid submitter_uuid name type required readonly default_value title description prefillable
                       preferences conditions validation areas].freeze

    module_function

    def convert(fields:, selections:, name:, required:, references:, uuid_generator: -> { SecureRandom.uuid })
      validate_group_arguments!(fields, selections, name, required, references)
      field_index = index_fields!(fields)
      ids, labels = selection_values!(selections)
      selected, role = selected_checkboxes!(ids, field_index)

      selected.each { |field| validate_checkbox!(field) }
      other_fields = fields.reject { |field| ids.include?(field['uuid']) }
      if references_ids?(other_fields, ids) || references_ids?(references, ids)
        raise InvalidRoute, 'A selected checkbox is used elsewhere'
      end
      if other_fields.any? { |field| field['submitter_uuid'] == role && field['name'].to_s.casecmp?(name.strip) }
        raise InvalidRoute, 'A field with this name already exists for this signer'
      end

      new_ids = generate_unique_ids!(selections.size + 1, uuid_generator, field_index)
      options = labels.each_with_index.map { |label, index| { 'uuid' => new_ids[index + 1], 'value' => label.strip } }
      areas = selected.each_with_index.flat_map do |field, index|
        field.fetch('areas').map { |area| copy_data(area).merge('option_uuid' => options[index]['uuid']) }
      end
      group = { 'uuid' => new_ids.first, 'submitter_uuid' => role, 'name' => name.strip,
                'type' => 'radio', 'required' => required, 'preferences' => {}, 'options' => options, 'areas' => areas }

      insertion = fields.index { |field| ids.include?(field['uuid']) }
      remaining = fields.reject { |field| ids.include?(field['uuid']) }.map { |field| copy_data(field) }
      remaining.insert(insertion, group)
    end

    def validate_group_arguments!(fields, selections, name, required, references)
      raise InvalidRoute, 'Fields must be a list' unless fields.is_a?(Array)
      raise InvalidRoute, 'Choose at least two checkboxes' unless selections.is_a?(Array) && selections.size >= 2
      raise InvalidRoute, 'A group name is required' unless name.is_a?(String) && !name.strip.empty?
      raise InvalidRoute, 'Required setting must be true or false' unless [true, false].include?(required)
      raise InvalidRoute, 'Template references must be provided' unless references.is_a?(Array) ||
                                                                        references.is_a?(Hash)
    end

    def index_fields!(fields)
      fields.each_with_object({}) do |field, index|
        unless field.is_a?(Hash) && field['uuid'].is_a?(String) && !field['uuid'].empty?
          raise InvalidRoute,
                'Invalid field ID'
        end
        raise InvalidRoute, 'Duplicate field ID' if index.key?(field['uuid'])

        index[field['uuid']] = field
      end
    end

    def selection_values!(selections)
      ids = selections.map { |selection| selection.is_a?(Hash) && selection['field_uuid'] }
      labels = selections.map { |selection| selection.is_a?(Hash) && selection['value'] }
      raise InvalidRoute, 'Duplicate checkbox selection' unless ids.all?(String) && ids.uniq.size == ids.size
      unless labels.all? { |label| label.is_a?(String) && !label.strip.empty? } &&
             labels.map { |label| label.strip.downcase }.uniq.size == labels.size
        raise InvalidRoute, 'Give each answer a different label'
      end

      [ids, labels]
    end

    def selected_checkboxes!(ids, field_index)
      selected = ids.map { |id| field_index[id] }
      raise InvalidRoute, 'Select existing checkboxes' unless selected.all? do |field|
        field && field['type'] == 'checkbox'
      end

      # This module also runs without Rails, where Array#pluck is unavailable.
      # rubocop:disable-next Rails/Pluck
      roles = selected.map { |field| field['submitter_uuid'] }.uniq
      unless roles.size == 1 && roles.first.is_a?(String) && !roles.first.empty?
        raise InvalidRoute,
              'Checkboxes must belong to one signer'
      end
      [selected, roles.first]
    end

    def generate_unique_ids!(count, uuid_generator, field_index)
      new_ids = Array.new(count) { uuid_generator.call }
      unless new_ids.all? do |id|
        id.is_a?(String) && !id.empty? && !field_index.key?(id)
      end && new_ids.uniq.size == new_ids.size
        raise InvalidRoute, 'Unable to create unique field IDs'
      end

      new_ids
    end

    def validate_checkbox!(field)
      if unsupported_checkbox_settings?(field)
        raise InvalidRoute, 'Selected checkbox has settings that cannot be combined safely'
      end

      areas = field['areas']
      raise InvalidRoute, 'Selected checkbox has no position' unless areas.is_a?(Array) && !areas.empty?

      areas.each do |area|
        raise InvalidRoute, 'Selected checkbox has an invalid position' unless valid_checkbox_area?(area)
      end
    end

    # This helper also runs outside Rails, where ActiveSupport's exclude? is unavailable.
    # rubocop:disable-next Rails/NegateInclude
    def unsupported_checkbox_settings?(field)
      (field.keys - CHECKBOX_KEYS).any? || ![nil, false].include?(field['readonly']) ||
        ![nil, false].include?(field['prefillable']) ||
        ![nil, false, ''].include?(field['default_value']) ||
        !empty_setting?(field['conditions']) || !empty_setting?(field['preferences']) ||
        !empty_setting?(field['validation'])
    end

    def valid_checkbox_area?(area)
      area.is_a?(Hash) && area['attachment_uuid'].is_a?(String) && !area['attachment_uuid'].empty? &&
        area['page'].is_a?(Integer) && area['page'] >= 0 &&
        %w[x y w h].all? { |key| area[key].is_a?(Numeric) && area[key].finite? } &&
        area['w'].positive? && area['h'].positive? && area['x'] >= 0 && area['y'] >= 0 &&
        area['x'] + area['w'] <= 1.000001 && area['y'] + area['h'] <= 1.000001 && !area.key?('option_uuid')
    end

    def references_ids?(value, ids)
      case value
      when Hash then value.any? { |key, item| ids.include?(key) || references_ids?(item, ids) }
      when Array then value.any? { |item| references_ids?(item, ids) }
      when String then ids.include?(value) || ids.any? { |id| value.match?(/\{\{\s*#{Regexp.escape(id)}\s*\}\}/) }
      else ids.include?(value)
      end
    end

    def empty_setting?(value)
      value.nil? || ((value.is_a?(Array) || value.is_a?(Hash)) && value.empty?)
    end

    def copy_data(value)
      case value
      when Hash then value.each_with_object({}) { |(key, item), result| result[copy_data(key)] = copy_data(item) }
      when Array then value.map { |item| copy_data(item) }
      when String then value.dup
      else value
      end
    end
  end
end
