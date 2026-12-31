# frozen_string_literal: true

require_relative 'option_identity'
require_relative 'output_pages'

module Branching
  # Resolves a frozen route using values already saved or normalized for each
  # signer role. This does not persist answers or enforce signing permissions.
  module SubmissionState
    module_function

    def call(graph:, fields:, documents:, values_by_role:, allow_output_overrides: false)
      raise InvalidRoute, 'Signer answers must be a map' unless values_by_role.is_a?(Hash)

      route = Route.new(graph, fields: fields, documents: documents, allow_output_overrides: allow_output_overrides)
      fields_by_id = {}
      fields.each { |field| fields_by_id[field['uuid']] = field }
      answers = {}

      loop do
        result = route.resolve(answers)
        field_id = result['pending_field']
        return build_state(result, answers, fields, graph, documents, allow_output_overrides) unless field_id

        field = fields_by_id.fetch(field_id)
        owner = field['submitter_uuid']
        raise InvalidRoute, 'Anchor has no signer role' unless owner.is_a?(String) && !owner.empty?

        # Blank labels are displayed using locale-dependent fallback text in
        # DocuSeal. Do not infer identity from that text across locale changes.
        options = field['options']
        unless options.all? { |option| option['value'].is_a?(String) && !option['value'].match?(/\A[[:space:]]*\z/) }
          raise InvalidRoute, 'Branching options need explicit labels'
        end

        values = values_by_role[owner]
        return build_state(result, answers, fields, graph, documents, allow_output_overrides) if values.nil?
        raise InvalidRoute, 'Signer values must be a map' unless values.is_a?(Hash)

        answer = OptionIdentity.from_label(field, values[field_id], fallback_word: 'Option')
        return build_state(result, answers, fields, graph, documents, allow_output_overrides) if answer.nil?

        answers[field_id] = answer
      end
    end

    def build_state(result, answers, fields, graph, documents, allow_output_overrides)
      selected_pages = result.fetch('pages').to_set { |page| [page['attachment_uuid'], page['page']] }
      areas_by_field = fields.each_with_object({}) do |field, visible|
        areas = Array(field['areas']).select do |area|
          raise InvalidRoute, 'Invalid field area' unless area.is_a?(Hash)

          selected_pages.include?([area['attachment_uuid'], area['page']])
        end
        visible[field['uuid']] = areas.map { |area| copy_data(area) } unless areas.empty?
      end

      if allow_output_overrides && output_overrides?(graph)
        output = OutputPages.call(graph: graph, fields: fields, documents: documents, answers: answers)
        unless output['pages'] == result['pages'] && output['pending_field'] == result['pending_field']
          raise InvalidRoute, 'The output page route does not match signer state'
        end

        result = result.merge('output_pages' => output.fetch('output_pages'))
      end

      result.merge('choice_ids' => answers.dup, 'areas_by_field' => areas_by_field)
    end

    def output_overrides?(graph)
      graph.fetch('nodes').values.any? do |node|
        node['type'] == 'choice' && node.key?('output_overrides')
      end
    end

    def copy_data(value)
      case value
      when Hash then value.each_with_object({}) { |(key, item), result| result[key] = copy_data(item) }
      when Array then value.map { |item| copy_data(item) }
      when String then value.dup
      else value
      end
    end
    private_class_method :build_state, :output_overrides?, :copy_data
  end
end
