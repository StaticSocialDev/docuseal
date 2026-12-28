# frozen_string_literal: true

module Branching
  # The caller holds the submission lock and has already checked that this
  # page is selected and that the viewer may access it.
  module PagePreview
    module_function

    def call(submission, page)
      document = submission.branching_source_documents_attachments.preload(:blob).find_by(uuid: page['attachment_uuid'])
      return unless document

      preview = document.preview_images_attachments.joins(:blob)
                        .find_by(active_storage_blobs: { filename: ["#{page['page']}.png", "#{page['page']}.jpg"] })
      if preview.nil? && document.content_type == 'application/pdf'
        preview = document.blob.open do |file|
          Templates::ProcessDocument.generate_pdf_preview_from_io(document, file, page['page'])
        end
      end
      if preview.nil? && page['page'].zero? && %w[image/png image/jpeg].include?(document.content_type)
        return [document.download, document.content_type]
      end
      return unless preview && %w[image/png image/jpeg].include?(preview.content_type)

      [preview.download, preview.content_type]
    end
  end
end
