# frozen_string_literal: true

require 'set'
require_relative 'invalid_route'

module Branching
  # Reject only document conditions that are certainly false for a route.
  # A condition on a selected or unplaced field remains unknown: a signer or
  # prefill may still change it. Completion performs the definitive check.
  module DocumentConditionCoverage
    module_function

    def call(fields:, schema:, pages:, output_pages: [])
      raise InvalidRoute, 'Missing document conditions' unless fields.is_a?(Array) && schema.is_a?(Array)

      selected = pages.map { |page| [page['attachment_uuid'], page['page']] }.to_set
      documents = (pages + output_pages).pluck('attachment_uuid').to_set
      fields_by_id = fields.index_by { |field| field['uuid'] }

      schema.each do |document|
        next unless documents.include?(document['attachment_uuid'])
        next if document['conditions'].blank?

        terms = []
        document['conditions'].each do |condition|
          raise InvalidRoute, 'Invalid document condition' unless condition.is_a?(Hash)

          value = condition_value(condition, fields_by_id, selected)
          if condition['operation'] == 'or' && !terms.empty?
            terms << either(terms.pop, value)
          else
            terms << value
          end
        end
        next unless terms.include?(false)

        name = document['name'].presence || 'A selected document'
        raise InvalidRoute, "Document conditions cannot be satisfied on this route for #{name}"
      end
      true
    end

    def condition_value(condition, fields_by_id, selected)
      field = fields_by_id[condition['field_uuid']]
      areas = field&.dig('areas')
      return nil unless areas.is_a?(Array) && areas.any? && areas.all? { |area| area.is_a?(Hash) }
      return nil if areas.any? { |area| selected.include?([area['attachment_uuid'], area['page']]) }

      Submitters::SubmitValues.check_field_condition(condition, {}, fields_by_id)
    end
    private_class_method :condition_value

    def either(left, right)
      return true if left == true || right == true
      return false if left == false && right == false

      nil
    end
    private_class_method :either
  end
end
