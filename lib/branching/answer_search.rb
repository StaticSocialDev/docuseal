# frozen_string_literal: true

require_relative 'route_lock'
require_relative 'visible_pages'
require_relative 'visible_values'

module Branching
  # Plain DocuSeal value search narrows by the stored JSON first. For branched
  # requests, confirm each candidate against the current selected pages before
  # returning its ID: unfinished requests can retain previous-path answers.
  module AnswerSearch
    FULLTEXT_BATCH_SIZE = 50

    module_function

    def submission_ids(scope, keyword)
      term = "%#{ActiveRecord::Base.sanitize_sql_like(keyword.downcase)}%"
      # LOWER produces a text expression, so Rails does not serialize the LIKE
      # pattern as JSON using the model's values attribute type.
      stored_values = Arel::Nodes::NamedFunction.new('LOWER', [Submitter.arel_table[:values]])
      candidates = Submitter.where(stored_values.matches(term)).select(:submission_id)
      ids = scope.where.not(template_page_branching: nil).where(id: candidates).reorder(nil).distinct.pluck(:id)

      ids.select do |id|
        Submission.transaction do
          submission = Submission.lock.find_by(id:)
          next false if submission.nil? || submission.template_page_branching.nil?

          state = RouteLock.read_state(submission)
          visible = VisibleValues.call(submission, state)
          VisiblePages.assert_documents_match!(submission, state, visible)
          fields = submission.template_fields.index_by { |field| field['uuid'] }
          submission.submitters.any? do |signer|
            selected_values = signer.values.select do |field_id, _value|
              visible.key?(field_id) && fields.dig(field_id, 'submitter_uuid') == signer.uuid
            end
            ActiveSupport::JSON.encode(selected_values).downcase.include?(keyword.downcase)
          end
        rescue InvalidRoute
          false
        end
      end
    end

    # The ordinary index may contain answers from a formerly selected path.
    # Match fresh selected values using the same PostgreSQL text query that
    # DocuSeal uses, without publishing a new persistent answer index.
    def fulltext_matches(scope, query, signer_scope: nil)
      allowed = if signer_scope
                  signer_scope.reorder(nil).distinct.pluck(:id, :submission_id).group_by(&:last)
                              .transform_values { |pairs| pairs.map(&:first).to_set }
                end
      ids = scope.where.not(template_page_branching: nil).reorder(nil).distinct.pluck(:id)
      ids &= allowed.keys if allowed
      condition = SearchEntry.sanitize_sql_array(query)
      matches = []

      ids.each_slice(FULLTEXT_BATCH_SIZE) do |batch|
        entries = Submission.transaction do
          # Lock in ID order and load each batch's signers and copied source
          # documents together. The lock covers the selected-route projection.
          requests = Submission.where(id: batch).order(:id).lock
                               .preload(:submitters, branching_source_documents_attachments: :blob).to_a
          requests.flat_map { |submission| fulltext_entries(submission, allowed&.fetch(submission.id, nil)) }
        end
        next if entries.empty?

        sql = <<~SQL.squish
          SELECT id FROM (
            SELECT (item->>'id')::bigint AS id,
              setweight(to_tsvector(item->>'text'), 'D') ||
                array_to_tsvector(ARRAY(SELECT jsonb_array_elements_text(item->'hyphens'))) AS tsvector,
              ''::tsvector AS ngram
            FROM jsonb_array_elements($1::jsonb) AS item
          ) AS selected_answers WHERE #{condition}
        SQL
        matched_ids = SearchEntry.connection.raw_connection.exec_params(sql, [ActiveSupport::JSON.encode(entries)])
                                 .column_values(0).map(&:to_i).to_set
        matches.concat(entries.select { |entry| matched_ids.include?(entry[:id]) })
      end

      [matches.pluck(:submission_id).uniq, matches.pluck(:id).uniq]
    end

    def fulltext_entries(submission, allowed_signers)
      return [] if submission.template_page_branching.nil?

      documents = submission.branching_source_documents_attachments.to_a
      state = RouteLock.read_state(submission, documents:, preloaded_signers: true)
      visible = VisibleValues.call(submission, state)
      VisiblePages.assert_documents_match!(submission, state, visible)
      fields = submission.template_fields.index_by { |field| field['uuid'] }
      submission.submitters.filter_map do |signer|
        next if allowed_signers && !allowed_signers.include?(signer.id)

        values = signer.values.filter_map do |field_id, value|
          value if visible.key?(field_id) && fields.dig(field_id, 'submitter_uuid') == signer.uuid
        end.flatten.filter_map do |value|
          if !value.is_a?(String) || value.length > SearchEntries::MAX_VALUE_LENGTH || SearchEntries::UUID_REGEXP.match?(value)
            next
          end

          TextUtils.transliterate(value)
        end
        text = values.uniq.join(' ').downcase.delete("\0")
        next if text.blank?

        clean = text.tr('\\', ' ')
        hyphens = (clean.scan(/\b[^\s]*?\d-[^\s]+?\b/) + clean.scan(/\b[^\s]+-\d[^\s]*?\b/)).uniq.map do |word|
          word.delete("'")
        end
        { id: signer.id, submission_id: submission.id, text:, hyphens: }
      end
    rescue InvalidRoute
      []
    end
    private_class_method :fulltext_entries
  end
end
