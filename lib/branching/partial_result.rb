# frozen_string_literal: true

require_relative 'visible_pages'
require_relative 'output_pdf'
require_relative 'result_pdf'
require_relative 'source_documents'

module Branching
  # Prepare outside the submission lock, then recheck the route and signer
  # before returning bytes. An unsigned partial contains original PDF widgets;
  # once a signer has completed, their signed result is used instead.
  module PartialResult
    module_function

    def call(submission, signer_id:, slug:, authorize:)
      4.times do
        snapshot = capture_snapshot(submission, signer_id:, slug:, authorize:)
        bytes, attachment = prepare_result(submission, snapshot)
        complete = publish_if_current(submission, signer_id:, slug:, authorize:, snapshot:, attachment:) do
          yield bytes, attachment || snapshot[:documents]
        end
        return if complete
      end
      raise InvalidRoute, 'The route changed while the document was prepared'
    end

    def capture_snapshot(submission, signer_id:, slug:, authorize:)
      submission.with_lock do
        signer = submission.submitters.find_by(id: signer_id, slug:)
        raise InvalidRoute, 'The signer is unavailable' unless signer

        authorize.call(submission, signer)
        state = VisiblePages.call(signer)
        pages = state.fetch('pages').deep_dup
        output_pages = state.fetch('output_pages', pages).deep_dup
        raise InvalidRoute, 'No pages are available' if pages.empty?

        latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
        selected_ids = OutputPdf.source_ids(pages, output_pages)
        sources = SourceDocuments.call(submission) unless latest
        documents = if sources
                      sources.select { |document| selected_ids.include?(document.uuid) }
                    else
                      submission.schema_documents.where(uuid: selected_ids).preload(:blob).to_a
                    end
        raise InvalidRoute, 'A selected document is unavailable' unless documents.size == selected_ids.size

        source_keys = sources&.map { |document| [document.id, document.uuid, document.blob_id] }
        { pages:, output_pages:, latest:, documents:, sources:, source_keys: }
      end
    end
    private_class_method :capture_snapshot

    def prepare_result(submission, snapshot)
      attachment = nil
      bytes = if snapshot[:latest]
                results = Submissions::EnsureResultGenerated.call(snapshot[:latest]).to_a
                unless results.one? && results.first.metadata['original_uuid'] == ResultPdf.output_uuid(submission)
                  raise InvalidRoute, 'The selected result is unavailable'
                end

                attachment = results.first
                attachment.download
              else
                documents = snapshot[:documents].to_h do |document|
                  pdf = if document.image?
                          Submissions::GenerateResultAttachments.build_pdf_from_image(document)
                        else
                          HexaPDF::Document.new(io: StringIO.new(document.download))
                        end
                  [document.uuid, pdf]
                end
                pdf = OutputPdf.prepare(documents:, pages: snapshot[:pages], output_pages: snapshot[:output_pages],
                                        preserve_forms: true).first
                output = StringIO.new
                pdf.write(output, validate: false)
                output.string
              end
      [bytes, attachment]
    end
    private_class_method :prepare_result

    def publish_if_current(submission, signer_id:, slug:, authorize:, snapshot:, attachment:)
      submission.with_lock do
        signer = submission.submitters.find_by(id: signer_id, slug:)
        raise InvalidRoute, 'The signer is unavailable' unless signer

        authorize.call(submission, signer)
        state = VisiblePages.call(signer)
        latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
        next false unless state['pages'] == snapshot[:pages] && latest&.id == snapshot[:latest]&.id
        next false unless state.fetch('output_pages', state['pages']) == snapshot[:output_pages]
        if !attachment && SourceDocuments.call(submission).map do |document|
          [document.id, document.uuid, document.blob_id]
        end != snapshot[:source_keys]
          next false
        end
        if attachment && !ActiveStorage::Attachment.exists?(id: attachment.id)
          raise InvalidRoute, 'The selected result is unavailable'
        end

        yield
        true
      end
    end
    private_class_method :publish_if_current
  end
end
