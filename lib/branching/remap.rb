# frozen_string_literal: true

require 'json'

module Branching
  # Clone operations assign new IDs to fields and document attachments. Keep
  # unresolved references intact so route validation can identify them later.
  module Remap
    OUTPUT_PAGE_KEYS = %w[from to].freeze

    module_function

    def field_ids(graph, replacements)
      remap(graph) do |node|
        next unless node['type'] == 'choice'

        old_id = node['field_uuid']
        node['field_uuid'] = replacements.fetch(old_id, old_id)
      end
    end

    def document_ids(graph, replacements)
      remap(graph) do |node|
        each_page_reference(node) do |page|
          old_id = page['attachment_uuid']
          page['attachment_uuid'] = replacements.fetch(old_id, old_id)
        end
      end
    end

    # Follow the same source-page mapping used for field areas when pages are
    # reordered, moved or replaced in the document editor. Unmapped pages
    # keep their old references so validation can flag deleted route pages.
    def page_positions(graph, mapping)
      remap(graph) do |node|
        each_page_reference(node) do |page|
          target = mapping[[page['attachment_uuid'], page['page']]]
          next unless target

          page['attachment_uuid'], page['page'] = target.first(2)
        end
      end
    end

    # Alternate output pages are references to the same source documents and
    # need the same snapshot, clone and document-edit remapping as route pages.
    def each_page_reference(node)
      yield node['page'] if node['type'] == 'page' && node['page'].is_a?(Hash)
      return unless node['type'] == 'choice' && node['output_overrides'].is_a?(Hash)

      node['output_overrides'].each_value do |mappings|
        next unless mappings.is_a?(Array)

        mappings.each do |mapping|
          next unless mapping.is_a?(Hash)

          OUTPUT_PAGE_KEYS.each { |key| yield mapping[key] if mapping[key].is_a?(Hash) }
        end
      end
    end
    private_class_method :each_page_reference

    def remap(graph)
      return if graph.nil?

      result = JSON.parse(JSON.generate(graph))
      nodes = result.is_a?(Hash) ? result['nodes'] : nil
      nodes.each_value { |node| yield node if node.is_a?(Hash) } if nodes.is_a?(Hash)
      result
    end
    private_class_method :remap
  end
end
