# frozen_string_literal: true

require 'digest'
require 'stringio'
require_relative 'invalid_route'

module Branching
  # Compare the prepared page backgrounds before transferring fields from one
  # source to another. This checks visible rendering at a bounded resolution;
  # it does not establish equality of every PDF object or invisible property.
  class MatchingPageAppearance
    MAX_WIDTH = 1400
    MAX_HEIGHT = 2200

    def initialize(documents)
      @documents = documents
      @serialized = {}
      @fingerprints = {}
    end

    def check!(pages, output_pages)
      pages.zip(output_pages).each do |shown, output|
        next if shown == output
        next if fingerprint(shown) == fingerprint(output)

        raise InvalidRoute, 'Matching shared pages look different. Choose pages with the same visible content.'
      end
    end

    private

    def fingerprint(reference)
      key = [reference.fetch('attachment_uuid'), reference.fetch('page')]
      @fingerprints[key] ||= begin
        bytes = (@serialized[key.first] ||= serialize_document(key.first))
        Pdfium::Document.open_bytes(bytes) do |document|
          page = document.get_page(key.last)
          begin
            unless page.width.finite? && page.height.finite? && page.width.positive? && page.height.positive?
              raise InvalidRoute, 'A matching shared page has unsupported dimensions'
            end

            width = [MAX_WIDTH, (MAX_HEIGHT * page.width / page.height).floor].min
            raise InvalidRoute, 'A matching shared page has unsupported dimensions' if width < 1

            bitmap, actual_width, actual_height = page.render_to_bitmap(width: width)
            [actual_width, actual_height, Digest::SHA256.digest(bitmap)]
          ensure
            page&.close
          end
        end
      end
    rescue Pdfium::PdfiumError, HexaPDF::Error
      raise InvalidRoute, 'A matching shared page could not be checked. Review the source documents.'
    end

    def serialize_document(id)
      document = @documents.fetch(id) { raise InvalidRoute, 'A matching shared document is unavailable' }
      io = StringIO.new
      document.write(io, validate: false)
      io.string
    end
  end
end
