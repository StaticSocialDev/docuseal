# frozen_string_literal: true

require_relative 'output_pdf'
require_relative 'visible_pages'
require_relative 'source_documents'

module Branching
  # Prepare the selected PDF before applying the current signer's fields.
  # Branches remain guarded until output, audit and all access paths are tested.
  module ResultPdf
    KEY = '__branching_result__'

    module_function

    def prepare(submitter, flatten:, incremental:)
      submission, pages, output_pages, previous_id = snapshot(submitter)
      page_map = OutputPdf.field_page_map(pages, output_pages)

      pdf = if previous_id
              previous = Submitter.find(previous_id)
              attachments = Submissions::EnsureResultGenerated.call(previous).to_a
              unless attachments.one? && attachments.first.metadata['original_uuid'] == output_uuid(submission)
                raise InvalidRoute, 'Previous selected-path result is unavailable'
              end

              HexaPDF::Document.new(io: StringIO.new(attachments.first.download))
            else
              available_ids = SourceDocuments.call(submission).map(&:uuid)
              source_ids = OutputPdf.source_ids(pages, output_pages)
              raise InvalidRoute, 'A selected source document is unavailable' unless (source_ids - available_ids).empty?

              documents = Submissions::GenerateResultAttachments.build_pdfs_index(
                submission, flatten:, incremental:, source_only: true,
                            allowed_document_uuids: source_ids
              )
              raise InvalidRoute, 'A source document is unavailable' unless documents.size == source_ids.size

              OutputPdf.prepare(documents:, pages:, output_pages:).first
            end
      raise InvalidRoute, 'Previous selected-path page count changed' unless pdf.pages.size == pages.size

      [{ KEY => pdf }, page_map, previous_id.present?]
    end

    def output_uuid(submission)
      "branching-#{submission.id}"
    end

    def snapshot(submitter)
      Submission.transaction do
        submission = Submission.lock.find(submitter.submission_id)
        fresh = submission.submitters.find(submitter.id)
        fresh.association(:submission).target = submission
        raise InvalidRoute, 'Signer has not completed' unless fresh.completed_at?
        raise InvalidRoute, 'The selected route is not locked' if submission.branching_locked_route.nil?

        state = VisiblePages.call(fresh)
        raise InvalidRoute, 'The selected route is incomplete' if state['pending_field']

        signers = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).pluck(:id)
        index = signers.index(fresh.id)
        raise InvalidRoute, 'Signer is unavailable' unless index

        pages = state.fetch('pages').deep_dup
        output_pages = state.fetch('output_pages', pages).deep_dup
        [submission, pages, output_pages, index.positive? ? signers[index - 1] : nil]
      end
    end
    private_class_method :snapshot
  end
end
