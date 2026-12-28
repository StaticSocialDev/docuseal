# frozen_string_literal: true

require_relative 'invalid_route'

module Branching
  # Keep excluded source documents available for page-stream comparisons.
  module SourceDocuments
    module_function

    def call(submission)
      schema = submission.template_schema
      raise InvalidRoute, 'The document snapshot is unavailable' unless schema.is_a?(Array)

      ids = schema.map { |item| item.is_a?(Hash) && item['attachment_uuid'] }
      unless ids.all? { |id| id.is_a?(String) && id.present? } && ids.uniq.size == ids.size
        raise InvalidRoute, 'The document snapshot is invalid'
      end

      documents = submission.schema_documents.preload(:blob).to_a
      by_id = documents.index_by(&:uuid)
      unless documents.size == ids.size && by_id.size == ids.size && ids.all? { |id| by_id[id]&.blob.present? }
        raise InvalidRoute, 'A source document is unavailable'
      end

      ids.map { |id| by_id.fetch(id) }
    end
  end
end
