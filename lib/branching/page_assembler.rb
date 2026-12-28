# frozen_string_literal: true

require 'set'
require 'stringio'
require_relative 'invalid_route'

module Branching
  # Assemble already-prepared source PDFs in route order. Callers still need
  # to validate the route, annotations and every other output access path.
  module PageAssembler
    MARKUP_ANNOTATIONS = %i[Text FreeText Line Square Circle Polygon PolyLine Highlight Underline
                            Squiggly StrikeOut Stamp Ink Caret Popup].freeze
    LINK_KEYS = %i[Type Subtype Rect Border C F H A Dest P BS QuadPoints NM M Contents StructParent AP AS].freeze

    module_function

    def call(documents:, pages:, preserve_forms: false)
      raise InvalidRoute, 'Documents must be a map' unless documents.is_a?(Hash)
      raise InvalidRoute, 'A route must contain a page' unless pages.is_a?(Array) && !pages.empty?

      source_pages = pages.map do |source|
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

      selected_pages = Hash.new { |hash, document| hash[document] = Set.new }
      source_pages.each do |document, index|
        page = document.pages[index]
        selected_pages[document].add([page.oid, page.gen])
      end

      # A link to a page outside the route cannot work in the finished PDF.
      # Keep its appearance, but remove its destination in the imported copy.
      # The original PDF remains unchanged.
      inactive_links = Hash.new { |hash, index| hash[index] = [] }
      all_pages = {}
      source_pages.each_with_index do |(document, index), output_index|
        page = document.pages[index]
        annotations = page[:Annots]
        if annotations
          supported = annotations.respond_to?(:each_with_index) && annotations.each_with_index.all? do |annotation, annotation_index|
            if supported_annotation?(annotation, preserve_forms:, document:,
                                                 selected_pages: selected_pages.fetch(document))
              true
            else
              all_pages[document] ||= document.pages.map { |item| [item.oid, item.gen] }.to_set
              if omitted_page_link?(annotation, document, selected_pages.fetch(document), all_pages.fetch(document))
                inactive_links[output_index] << annotation_index
                true
              else
                false
              end
            end
          end
          raise InvalidRoute, 'A selected PDF page contains unsupported annotations' unless supported
        end
      end

      # Named destinations live in the source catalog, which is not copied
      # when selected pages are imported. Record their resolved page targets;
      # replace the names on the imported annotations after all pages exist.
      named_links = []
      source_pages.each_with_index do |(document, index), output_index|
        (document.pages[index][:Annots] || []).each_with_index do |annotation, annotation_index|
          next unless annotation[:Subtype] == :Link
          next if inactive_links[output_index].include?(annotation_index)

          action = annotation[:A]
          key = annotation[:Dest] ? :Dest : (action && action[:S] == :GoTo ? :D : nil)
          container = key == :D ? action : annotation
          destination = key && container[key]
          next unless destination.is_a?(String) || destination.is_a?(Symbol)

          resolved = resolve_named_destination(document, destination)
          named_links << [output_index, annotation_index, key, resolved.to_a]
        end
      end

      source_pages.map(&:first).uniq.each { |document| document.dispatch_message(:complete_objects) }
      result = HexaPDF::Document.new
      imported_by_source = Hash.new { |hash, document| hash[document] = [] }
      source_pages.each do |document, index|
        imported = result.import(document.pages[index])
        result.pages << imported
        imported_by_source[document] << imported
      end
      inactive_links.each do |output_index, indexes|
        indexes.each do |annotation_index|
          annotation = result.pages[output_index][:Annots][annotation_index]
          annotation.delete(:Dest)
          annotation.delete(:A)
        end
      end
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
      if preserve_forms
        imported_by_source.each do |document, imported_pages|
          result.task(:merge_acro_form, source: document, pages: imported_pages) if document.acro_form
        end
        restore_single_source_field_names!(result) if imported_by_source.one?
      end

      # Imported pages can share resources with excluded pages. Remove unused
      # page XObjects and unreachable objects before writing the first result.
      result.task(:optimize, prune_page_resources: true, compact: true)

      # A link or annotation can pull an excluded page into the output as an
      # orphan object even though it is absent from the visible page tree.
      # Serialize first so deferred imports are present, then fail closed if a
      # page object exists outside that tree. Selected pages may legitimately
      # share resources with omitted pages; their streams are preserved when
      # needed, so this is not a guarantee about hidden PDF content.
      output = StringIO.new
      result.write(output, validate: false)
      output.rewind
      result = HexaPDF::Document.new(io: output)
      visible_ids = result.pages.map { |page| [page.oid, page.gen] }.to_set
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

      case action[:S]
      when :URI
        (action.value.keys - %i[Type S URI IsMap]).empty? && action[:URI].is_a?(String) && !action[:URI].empty?
      when :GoTo
        (action.value.keys - %i[Type S D]).empty? && internal_destination?(action[:D], document, selected_pages)
      else
        false
      end
    end
    private_class_method :supported_annotation?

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
    def restore_single_source_field_names!(document)
      form = document.acro_form
      return unless form && form.root_fields.size == 1 && (!form[:CO] || form[:CO].empty?)

      namespace = form.root_fields.first
      return unless namespace[:T] == 'merged_1' && namespace[:Kids]

      children = namespace[:Kids].to_a
      return if children.empty?

      children.each do |field|
        %i[DA Q].each { |key| field[key] = namespace[key] if !field.key?(key) && namespace.key?(key) }
        field.delete(:Parent)
      end
      form[:Fields] = children
    end
    private_class_method :restore_single_source_field_names!
  end
end
