# frozen_string_literal: true

require 'set'
require_relative 'invalid_route'

module Branching
  # A page node emits a source page; a choice node chooses the next node.
  # Choice answers supplied here are option UUIDs, not DocuSeal's stored labels.
  class Route
    def initialize(graph, fields:, documents:, allow_output_overrides: false)
      # The experiment uses JSON-like inputs. Copy them so later edits to the
      # template's in-memory data cannot alter this route instance.
      @graph = copy_data(graph)
      @fields = copy_data(fields)
      @documents = copy_data(documents)
      @allow_output_overrides = allow_output_overrides
      validate!
    end

    # A missing answer pauses at the relevant choice. A completed route has
    # pending_field == nil, including when an option explicitly ends a path.
    def resolve(answers)
      raise InvalidRoute, 'Answers must be a map' unless answers.is_a?(Hash)

      pages = []
      id = @graph.fetch('entry')

      while id
        node = @graph.fetch('nodes').fetch(id)
        if node['type'] == 'page'
          pages << copy_data(node.fetch('page'))
          id = node['next']
        else
          field_uuid = node.fetch('field_uuid')
          option_uuid = answers[field_uuid]
          return { 'pages' => pages, 'pending_field' => field_uuid } if option_uuid.nil?

          choices = node.fetch('choices')
          raise InvalidRoute, 'Invalid choice answer' unless option_uuid.is_a?(String) && choices.key?(option_uuid)

          id = choices.fetch(option_uuid)
        end
      end

      { 'pages' => pages, 'pending_field' => nil }
    end

    private

    def copy_data(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), result|
          raise InvalidRoute, 'Data keys must be strings' unless key.is_a?(String)

          result[key.dup] = copy_data(item)
        end
      when Array
        value.map { |item| copy_data(item) }
      when String
        value.dup
      when Integer, Float, TrueClass, FalseClass, NilClass
        value
      else
        raise InvalidRoute, 'Unsupported data type'
      end
    end

    def validate!
      raise InvalidRoute, 'Route must be a map' unless @graph.is_a?(Hash)
      raise InvalidRoute, 'Fields must be a list' unless @fields.is_a?(Array)
      raise InvalidRoute, 'Documents must be a map' unless @documents.is_a?(Hash)

      nodes = @graph['nodes']
      entry = @graph['entry']
      raise InvalidRoute, 'Missing route nodes or entry' unless nodes.is_a?(Hash) && nodes.key?(entry)
      raise InvalidRoute, 'Invalid node ID' unless nodes.keys.all? { |id| id.is_a?(String) && !id.empty? }

      field_index = {}
      @fields.each do |field|
        unless field.is_a?(Hash) && field['uuid'].is_a?(String) && !field['uuid'].empty?
          raise InvalidRoute, 'Invalid field'
        end
        raise InvalidRoute, 'Duplicate field ID' if field_index.key?(field['uuid'])

        field_index[field['uuid']] = field
      end

      edges = {}
      nodes.each do |id, node|
        raise InvalidRoute, 'Invalid node' unless node.is_a?(Hash)

        edges[id] = case node['type']
                    when 'page'
                      validate_page!(node)
                      [node['next']]
                    when 'choice'
                      validate_choice!(node, field_index)
                      node['choices'].values
                    else
                      raise InvalidRoute, 'Unknown node type'
                    end.compact

        raise InvalidRoute, 'Missing destination' unless edges[id].all? { |target| nodes.key?(target) }
      end

      order = topological_order(nodes, edges)
      ensure_reachable!(entry, nodes, edges)
      ensure_anchors_available!(entry, nodes, edges, field_index, order)
    end

    def validate_page!(node)
      raise InvalidRoute, 'Missing page destination' unless node.key?('next')

      page = node['page']
      raise InvalidRoute, 'Missing source page' unless page.is_a?(Hash)

      count = @documents[page['attachment_uuid']]
      index = page['page']
      unless count.is_a?(Integer) && index.is_a?(Integer) && index >= 0 && index < count
        raise InvalidRoute, 'Unknown source page'
      end
    end

    def validate_choice!(node, field_index)
      if node.key?('output_overrides') && !@allow_output_overrides
        raise InvalidRoute, 'Matching output pages are not yet available'
      end

      field = field_index[node['field_uuid']]
      unless field && %w[radio select].include?(field['type'])
        raise InvalidRoute, 'Anchor must be a single-choice field'
      end

      options = field['options']
      raise InvalidRoute, 'Anchor has no options' unless options.is_a?(Array) && !options.empty?

      ids = options.map { |option| option.is_a?(Hash) ? option['uuid'] : nil }
      unless ids.all? { |id| id.is_a?(String) && !id.empty? } && ids.uniq.size == ids.size
        raise InvalidRoute, 'Invalid anchor options'
      end

      choices = node['choices']
      unless choices.is_a?(Hash) && choices.keys.all? { |id| id.is_a?(String) } && choices.keys.sort == ids.sort
        raise InvalidRoute, 'Map every anchor option'
      end
    end

    def topological_order(nodes, edges)
      indegree = nodes.keys.each_with_object({}) { |id, acc| acc[id] = 0 }
      edges.each_value { |targets| targets.each { |id| indegree[id] += 1 } }
      ready = indegree.select { |_id, degree| degree.zero? }.keys
      order = []

      until ready.empty?
        id = ready.pop
        order << id
        edges[id].each do |target|
          indegree[target] -= 1
          ready << target if indegree[target].zero?
        end
      end
      raise InvalidRoute, 'Route contains a cycle' unless order.size == nodes.size

      order
    end

    def ensure_reachable!(entry, nodes, edges)
      seen = Set.new
      remaining = [entry]
      until remaining.empty?
        id = remaining.pop
        next if seen.include?(id)

        seen.add(id)
        remaining.concat(edges[id])
      end
      raise InvalidRoute, 'Route contains unreachable nodes' unless seen.size == nodes.size
    end

    def ensure_anchors_available!(entry, nodes, edges, field_index, order)
      fields_on_page = anchor_options_by_page(nodes, field_index)
      available_before = { entry => Set.new }
      order.each do |id|
        available = available_before.fetch(id).dup
        node = nodes.fetch(id)
        if node['type'] == 'page'
          page = node.fetch('page')
          available.merge(fields_on_page[[page['attachment_uuid'], page['page']]])
        else
          field = field_index.fetch(node['field_uuid'])
          needed = field.fetch('options').map { |option| [field['uuid'], option['uuid']] }
          all_available = needed.all? { |item| available.include?(item) }
          raise InvalidRoute, 'Anchor is not on every preceding path' unless all_available
        end

        edges[id].each do |target|
          available_before[target] = if available_before.key?(target)
                                       available_before[target] & available
                                     else
                                       available.dup
                                     end
        end
      end
    end

    def anchor_options_by_page(nodes, field_index)
      fields_on_page = Hash.new { |hash, key| hash[key] = Set.new }
      anchor_ids = nodes.values.select { |node| node['type'] == 'choice' }.map { |node| node['field_uuid'] }.uniq
      anchor_ids.each do |field_id|
        field = field_index.fetch(field_id)
        option_ids = field.fetch('options').map { |option| option['uuid'] }
        Array(field['areas']).each do |area|
          raise InvalidRoute, 'Anchor has an invalid area' unless valid_area?(area)

          option_id = area['option_uuid']
          raise InvalidRoute, 'Anchor area references an unknown option' if option_id && !option_ids.include?(option_id)

          placed_options = option_id ? [option_id] : option_ids
          placed_options.each { |id| fields_on_page[[area['attachment_uuid'], area['page']]].add([field_id, id]) }
        end
      end
      fields_on_page
    end

    def valid_area?(area)
      return false unless area.is_a?(Hash)

      values = %w[x y w h].map { |key| area[key] }
      return false unless values.all? { |value| value.is_a?(Numeric) && value.finite? }

      x, y, width, height = values
      x >= 0 && y >= 0 && width.positive? && height.positive? &&
        x + width <= 1.0 + 1e-9 && y + height <= 1.0 + 1e-9
    end
  end
end
