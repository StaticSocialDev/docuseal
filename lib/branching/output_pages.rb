# frozen_string_literal: true

require_relative 'route'

module Branching
  # Resolve the page shown to a signer and, separately, the source page that
  # will eventually be placed in the finished PDF. This is a routing helper;
  # callers must still map fields, validate page equivalence, and use the
  # output pages in every PDF-generation path before exposing this feature.
  module OutputPages
    module_function

    def call(graph:, fields:, documents:, answers:)
      route = Route.new(graph, fields: fields, documents: documents, allow_output_overrides: true)
      state = route.resolve(answers)
      nodes = graph.fetch('nodes')
      shown = []
      output = []
      replacements = {}
      id = graph.fetch('entry')

      while id
        node = nodes.fetch(id)
        if node['type'] == 'page'
          page = copy_page(node.fetch('page'))
          shown << page
          output << copy_page(page)
          id = node.fetch('next')
          next
        end

        overrides = node['output_overrides']
        has_overrides = node.key?('output_overrides')
        validate_overrides!(overrides, node.fetch('choices'), documents) if has_overrides
        answer = answers[node.fetch('field_uuid')]
        break if answer.nil?

        (has_overrides ? overrides.fetch(answer) : []).each do |mapping|
          from = mapping.fetch('from')
          target = mapping.fetch('to')
          matches = shown.each_index.select { |index| shown[index] == from }
          raise InvalidRoute, 'The shared page must appear once before the choice' unless matches.one?

          key = [from.fetch('attachment_uuid'), from.fetch('page')]
          if replacements.key?(key) && replacements[key] != target
            raise InvalidRoute, 'A shared page has conflicting output documents'
          end

          replacements[key] = copy_page(target)
          output[matches.first] = copy_page(target)
        end
        id = node.fetch('choices').fetch(answer)
      end

      validate_output!(shown, output, state, replacements)
      { 'pages' => shown, 'output_pages' => output, 'pending_field' => state.fetch('pending_field') }
    end

    def validate_output!(shown, output, state, replacements)
      unless shown == state.fetch('pages') && output.size == shown.size
        raise InvalidRoute, 'The output pages do not match the resolved route'
      end
      return unless replacements.any? && output.uniq.size != output.size

      raise InvalidRoute, 'The matching output page is included more than once'
    end
    private_class_method :validate_output!

    def validate_overrides!(overrides, choices, documents)
      unless overrides.is_a?(Hash) && overrides.keys.sort == choices.keys.sort && overrides.values.all?(Array)
        raise InvalidRoute, 'Map the shared page for every choice'
      end

      overrides.each_value do |mappings|
        origins = []
        mappings.each do |mapping|
          unless mapping.is_a?(Hash) && mapping.keys.sort == %w[from to] &&
                 valid_page?(mapping['from'], documents) && valid_page?(mapping['to'], documents)
            raise InvalidRoute, 'Invalid shared output page mapping'
          end

          origins << mapping['from']
        end
        raise InvalidRoute, 'Duplicate shared output page mapping' unless origins.uniq.size == origins.size
      end
    end
    private_class_method :validate_overrides!

    def valid_page?(page, documents)
      return false unless page.is_a?(Hash) && page.keys.sort == %w[attachment_uuid page]

      count = documents[page['attachment_uuid']]
      count.is_a?(Integer) && page['page'].is_a?(Integer) && page['page'] >= 0 && page['page'] < count
    end
    private_class_method :valid_page?

    def copy_page(page)
      { 'attachment_uuid' => page.fetch('attachment_uuid').dup, 'page' => page.fetch('page') }
    end
    private_class_method :copy_page
  end
end
