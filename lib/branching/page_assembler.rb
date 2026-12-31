# frozen_string_literal: true

require 'stringio'
require_relative 'invalid_route'

module Branching
  # Assemble already-prepared source PDFs in route order. Callers still need
  # to validate the route, annotations and every other output access path.
  module PageAssembler
    MARKUP_ANNOTATIONS = %i[Text FreeText Line Square Circle Polygon PolyLine Highlight Underline
                            Squiggly StrikeOut Stamp Ink Caret Popup].freeze
    LINK_KEYS = %i[Type Subtype Rect Border C F H A Dest P BS QuadPoints NM M Contents StructParent AP AS].freeze
    INHERITED_FIELD_ATTRIBUTES = %i[DA Q].freeze

    module_function

    def call(documents:, pages:, preserve_forms: false)
      source_pages = resolve_source_pages(documents, pages)
      selected_pages = selected_page_ids(source_pages)
      inactive_links = find_inactive_links(source_pages, selected_pages, preserve_forms:)
      named_links = find_named_links(source_pages, inactive_links)

      source_pages.map(&:first).uniq.each { |document| document.dispatch_message(:complete_objects) }
      result, imported_by_source = import_pages(source_pages)
      remove_inactive_destinations!(result, inactive_links)
      restore_named_destinations!(result, source_pages, named_links)
      merge_forms!(result, imported_by_source) if preserve_forms
      finish_result(result)
    end

    def resolve_source_pages(documents, pages)
      raise InvalidRoute, 'Documents must be a map' unless documents.is_a?(Hash)
      raise InvalidRoute, 'A route must contain a page' unless pages.is_a?(Array) && !pages.empty?

      pages.map do |source|
        unless source.is_a?(Hash) && source['attachment_uuid'].is_a?(String) && source['page'].is_a?(Integer)
          raise InvalidRoute, 'Invalid source page'
        end

        document = documents[source['attachment_uuid']]
        index = source['page']
        unless document.is_a?(HexaPDF::Document) && index >= 0 && index < document.pages.size
          raise InvalidRoute, 'Source page is unavailable'
        end

        [document, index]
      end
    end

    def selected_page_ids(source_pages)
      selected = Hash.new { |hash, document| hash[document] = Set.new }
      source_pages.each do |document, index|
        page = document.pages[index]
        selected[document].add([page.oid, page.gen])
      end
      selected
    end

    # A link to an omitted page retains its appearance but loses its target.
    def find_inactive_links(source_pages, selected_pages, preserve_forms:)
      inactive_links = Hash.new { |hash, index| hash[index] = [] }
      all_pages = {}
      source_pages.each_with_index do |(document, index), output_index|
        annotations = document.pages[index][:Annots]
        next unless annotations

        supported = annotations.respond_to?(:each_with_index) &&
                    annotations.each_with_index.all? do |annotation, annotation_index|
                      if supported_annotation?(annotation, preserve_forms:, document:,
                                                           selected_pages: selected_pages.fetch(document))
                        true
                      else
                        all_pages[document] ||= document.pages.to_set { |item| [item.oid, item.gen] }
                        if omitted_page_link?(annotation, document, selected_pages.fetch(document),
                                              all_pages.fetch(document))
                          inactive_links[output_index] << annotation_index
                          true
                        else
                          false
                        end
                      end
                    end
        raise InvalidRoute, 'A selected PDF page contains unsupported annotations' unless supported
      end
      inactive_links
    end

    # Named destinations are stored in the source catalog, which is not copied.
    def find_named_links(source_pages, inactive_links)
      named_links = []
      source_pages.each_with_index do |(document, index), output_index|
        (document.pages[index][:Annots] || []).each_with_index do |annotation, annotation_index|
          next unless annotation[:Subtype] == :Link
          next if inactive_links[output_index].include?(annotation_index)

          action = annotation[:A]
          key = if annotation[:Dest]
                  :Dest
                elsif action && action[:S] == :GoTo
                  :D
                end
          container = key == :D ? action : annotation
          destination = key && container[key]
          next unless destination.is_a?(String) || destination.is_a?(Symbol)

          resolved = resolve_named_destination(document, destination)
          named_links << [output_index, annotation_index, key, resolved.to_a]
        end
      end
      named_links
    end

    def import_pages(source_pages)
      result = HexaPDF::Document.new
      imported_by_source = Hash.new { |hash, document| hash[document] = [] }
      source_pages.each do |document, index|
        imported = result.import(document.pages[index])
        result.pages << imported
        imported_by_source[document] << imported
      end
      [result, imported_by_source]
    end

    def remove_inactive_destinations!(result, inactive_links)
      inactive_links.each do |output_index, indexes|
        indexes.each do |annotation_index|
          annotation = result.pages[output_index][:Annots][annotation_index]
          annotation.delete(:Dest)
          annotation.delete(:A)
        end
      end
    end

    def restore_named_destinations!(result, source_pages, named_links)
      named_links.each do |output_index, annotation_index, key, destination|
        document = source_pages.fetch(output_index).first
        target = destination.first
        target_index = source_pages.index do |candidate, index|
          page = candidate.pages[index]
          candidate.equal?(document) && page.oid == target.oid && page.gen == target.gen
        end
        raise InvalidRoute, 'A named link points to an excluded page' unless target_index

        annotation = result.pages[output_index][:Annots][annotation_index]
        container = key == :D ? annotation[:A] : annotation
        container[key] = [result.pages[target_index], *destination.drop(1)]
      end
    end

    def merge_forms!(result, imported_by_source)
      imported_by_source.each do |document, imported_pages|
        result.task(:merge_acro_form, source: document, pages: imported_pages) if document.acro_form
      end
      restore_single_source_field_names!(result) if imported_by_source.one?
    end

    def finish_result(result)
      # Remove unused resources, then check for omitted page objects that a
      # selected annotation or link may have imported outside the page tree.
      # Shared streams needed by selected pages remain; this is not a guarantee
      # that the output contains no hidden content from the source documents.
      result.task(:optimize, prune_page_resources: true, compact: true)
      output = StringIO.new
      result.write(output, validate: false)
      output.rewind
      result = HexaPDF::Document.new(io: output)
      visible_ids = result.pages.to_set { |page| [page.oid, page.gen] }
      result.each(only_current: true) do |object|
        next unless object.respond_to?(:type) && object.type == :Page
        next if visible_ids.include?([object.oid, object.gen])

        raise InvalidRoute, 'A selected page references an excluded PDF page'
      end
      result
    end

    # Preserve ordinary markup, external links and explicit internal
    # destinations that remain in the selected pages. Named link targets are
    # resolved to explicit output-page links.
    def supported_annotation?(annotation, preserve_forms:, document:, selected_pages:)
      return false unless annotation.respond_to?(:[]) && annotation.respond_to?(:value)
      return true if preserve_forms && annotation[:Subtype] == :Widget &&
                     annotation.respond_to?(:form_field) && annotation.form_field
      return true if annotation.value.is_a?(Hash) && MARKUP_ANNOTATIONS.include?(annotation[:Subtype])
      return false unless annotation[:Subtype] == :Link && annotation.value.is_a?(Hash)

      return false unless (annotation.value.keys - LINK_KEYS).empty?

      action = annotation[:A]
      destination = annotation[:Dest]
      return false if action && destination
      return internal_destination?(destination, document, selected_pages) if destination
      return false unless action.respond_to?(:[]) && action.respond_to?(:value) && action.value.is_a?(Hash)

      supported_link_action?(action, document, selected_pages)
    end
    private_class_method :supported_annotation?

    def supported_link_action?(action, document, selected_pages)
      case action[:S]
      when :URI
        (action.value.keys - %i[Type S URI IsMap]).empty? && action[:URI].is_a?(String) && !action[:URI].empty?
      when :GoTo
        (action.value.keys - %i[Type S D]).empty? && internal_destination?(action[:D], document, selected_pages)
      else
        false
      end
    end
    private_class_method :supported_link_action?

    def omitted_page_link?(annotation, document, selected_pages, all_pages)
      return false unless annotation.respond_to?(:[]) && annotation.respond_to?(:value) &&
                          annotation[:Subtype] == :Link && annotation.value.is_a?(Hash)
      return false unless (annotation.value.keys - LINK_KEYS).empty?

      action = annotation[:A]
      destination = annotation[:Dest]
      return false if action && destination

      if action
        return false unless action.respond_to?(:value) && action.value.is_a?(Hash) && action[:S] == :GoTo &&
                            (action.value.keys - %i[Type S D]).empty?

        destination = action[:D]
      end
      internal_destination?(destination, document, all_pages) &&
        !internal_destination?(destination, document, selected_pages)
    end
    private_class_method :omitted_page_link?

    def internal_destination?(destination, document, selected_pages)
      if destination.is_a?(String) || destination.is_a?(Symbol)
        destination = resolve_named_destination(document, destination)
      end
      return false unless (destination.is_a?(HexaPDF::PDFArray) || destination.is_a?(Array)) && destination.size >= 2

      target = destination[0]
      return false unless target.is_a?(HexaPDF::Type::Page) && target.document.equal?(document) &&
                          selected_pages.include?([target.oid, target.gen])

      %i[XYZ Fit FitH FitV FitR FitB FitBH FitBV].include?(destination[1]) &&
        destination.to_a.drop(2).all? { |value| value.nil? || value.is_a?(Numeric) }
    end
    private_class_method :internal_destination?

    def resolve_named_destination(document, name)
      value = if name.is_a?(String)
                document.catalog[:Names]&.[](:Dests)&.find_entry(name)
              else
                document.catalog[:Dests]&.[](name)
              end
      value = document.deref(value) if value.is_a?(HexaPDF::Reference)
      value = value[:D] if value.is_a?(HexaPDF::Dictionary) || value.is_a?(Hash)
      value = document.wrap(value) if value.is_a?(Array)
      value
    end
    private_class_method :resolve_named_destination

    # HexaPDF namespaces merged fields to avoid collisions across documents.
    # With one source there are no cross-document collisions, so promote the
    # imported fields and retain their original names. Calculated fields can
    # contain rewritten name references; leave those in the library's safe
    # namespace until their scripts can be preserved without alteration.
    def calculation_order_empty?(form)
      order = form[:CO]
      return true unless order

      order.empty?
    end
    private_class_method :calculation_order_empty?

    def restore_single_source_field_names!(document)
      form = document.acro_form
      return unless form && form.root_fields.size == 1
      return unless calculation_order_empty?(form)

      namespace = form.root_fields.first
      return unless namespace[:T] == 'merged_1' && namespace[:Kids]

      children = namespace[:Kids].to_a
      return if children.empty?

      children.each do |field|
        INHERITED_FIELD_ATTRIBUTES.each { |key| field[key] = namespace[key] if !field.key?(key) && namespace.key?(key) }
        field.delete(:Parent)
      end
      form[:Fields] = children
    end
    private_class_method :restore_single_source_field_names!
  end
end
