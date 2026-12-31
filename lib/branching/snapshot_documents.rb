# frozen_string_literal: true

require_relative 'remap'
require_relative 'route'
require_relative 'pdf_preflight'
require_relative 'matched_outputs'

module Branching
  # Called inside the submission creation transaction, after locking the
  # template. Copies attachment records (not PDF bytes), with fresh IDs, so
  # later template edits cannot redirect this submission to another document.
  module SnapshotDocuments
    module_function

    def call(submission, source:)
      schema = submission.template_schema
      fields = submission.template_fields
      ids = validate_source!(source, schema, fields)

      attachments = if source.is_a?(Submission)
                      source.branching_source_documents_attachments
                    else
                      source.documents_attachments
                    end
      originals = attachments.where(uuid: ids).preload(:blob, preview_images_attachments: :blob).lock.to_a
      by_id = originals.index_by(&:uuid)
      unless originals.size == ids.size && by_id.size == ids.size
        raise InvalidRoute,
              'A source document is missing or ambiguous'
      end

      counts = originals.to_h do |document|
        count = document.image? ? 1 : document.metadata.dig('pdf', 'number_of_pages')
        [document.uuid, count]
      end
      allow_output_overrides = MatchedOutputs.enabled_for_creation?(submission)
      Route.new(submission.template_page_branching, fields:, documents: counts, allow_output_overrides:)

      replacements = copy_documents!(submission, ids, by_id)

      new_schema = schema.deep_dup
      new_schema.each { |item| item['attachment_uuid'] = replacements.fetch(item['attachment_uuid']) }
      new_fields = remap_fields!(fields, replacements)
      new_graph = Remap.document_ids(submission.template_page_branching, replacements)

      submission.update_columns(template_schema: new_schema, template_fields: new_fields,
                                template_page_branching: new_graph)
      submission.assign_attributes(template_schema: new_schema, template_fields: new_fields,
                                   template_page_branching: new_graph)
      if allow_output_overrides
        PdfPreflight.call(submission, allow_output_overrides: true)
      else
        PdfPreflight.call(submission)
      end
      submission
    end

    def validate_source!(source, schema, fields)
      raise InvalidRoute, 'Missing document snapshot source' unless source
      raise InvalidRoute, 'Missing document or field snapshot' unless schema.is_a?(Array) && fields.is_a?(Array)
      # A variables schema can also describe case data for uploaded PDFs.
      # Only dynamically generated documents require a different snapshot
      # lifecycle; static PDFs can retain variables without rendering changes.
      if schema.any? { |item| item.is_a?(Hash) && item['dynamic'] }
        raise InvalidRoute, 'Dynamic documents are not supported by branching yet'
      end

      ids = schema.map { |item| item.is_a?(Hash) && item['attachment_uuid'] }
      unless ids.all? { |id| id.is_a?(String) && !id.empty? } && ids.uniq.size == ids.size
        raise InvalidRoute, 'Invalid document snapshot schema'
      end

      ids
    end
    private_class_method :validate_source!

    def copy_documents!(submission, ids, by_id)
      ids.to_h do |old_id|
        original = by_id.fetch(old_id)
        copy = submission.branching_source_documents_attachments.create!(blob_id: original.blob_id)
        original.preview_images_attachments.each do |preview|
          copy.preview_images_attachments.create!(blob_id: preview.blob_id)
        end
        [old_id, copy.uuid]
      end
    end
    private_class_method :copy_documents!

    def remap_fields!(fields, replacements)
      new_fields = fields.deep_dup
      new_fields.each do |field|
        Array(field['areas']).each do |area|
          unless area.is_a?(Hash) && replacements.key?(area['attachment_uuid'])
            raise InvalidRoute,
                  'A field refers to an unknown document'
          end

          area['attachment_uuid'] = replacements.fetch(area['attachment_uuid'])
        end
      end
      new_fields
    end
    private_class_method :remap_fields!
  end
end
