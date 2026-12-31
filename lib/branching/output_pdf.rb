# frozen_string_literal: true

require_relative 'page_assembler'

module Branching
  # Assemble physical output pages while keeping field positions associated
  # with the pages the signer filled in. Equivalent-page content and field
  # mapping still need to be established when configuring a template.
  module OutputPdf
    module_function

    def prepare(documents:, pages:, output_pages:, preserve_forms: false)
      page_map = field_page_map(pages, output_pages)
      pages.zip(output_pages).each do |shown, target|
        next if shown == target

        original = document_page(documents, shown)
        replacement = document_page(documents, target)
        original_geometry = [original.box(:media).value, original.box(:crop).value, original[:Rotate].to_i % 360]
        replacement_geometry = [replacement.box(:media).value, replacement.box(:crop).value,
                                replacement[:Rotate].to_i % 360]
        unless original_geometry == replacement_geometry
          raise InvalidRoute,
                'The matching pages have different geometry'
        end
      end

      [PageAssembler.call(documents: documents, pages: output_pages, preserve_forms: preserve_forms), page_map]
    end

    def field_page_map(pages, output_pages)
      unless pages.is_a?(Array) && output_pages.is_a?(Array) && !pages.empty? && pages.size == output_pages.size
        raise InvalidRoute, 'Displayed and output page lists must match'
      end

      map = Hash.new { |hash, key| hash[key] = [] }
      pages.zip(output_pages).each_with_index do |(shown, target), index|
        raise InvalidRoute, 'Invalid output page' unless page_reference?(shown) && page_reference?(target)

        map[[shown['attachment_uuid'], shown['page']]] << index
      end
      map
    end

    # Shared-page substitution needs both the displayed source and its
    # selected replacement; other route documents need not be opened.
    def source_ids(pages, output_pages)
      field_page_map(pages, output_pages)
      (pages + output_pages).map { |page| page.fetch('attachment_uuid') }.uniq
    end

    def document_page(documents, reference)
      document = documents[reference['attachment_uuid']] if documents.is_a?(Hash)
      index = reference['page']
      unless document.is_a?(HexaPDF::Document) && index >= 0 && index < document.pages.size
        raise InvalidRoute, 'A matching page is unavailable'
      end

      document.pages[index]
    end
    private_class_method :document_page

    def page_reference?(value)
      value.is_a?(Hash) && value['attachment_uuid'].is_a?(String) && !value['attachment_uuid'].empty? &&
        value['page'].is_a?(Integer) && value['page'] >= 0
    end
    private_class_method :page_reference?
  end
end
