# frozen_string_literal: true

require_relative '../branching/visible_pages'
require_relative '../branching/result_pdf'

module Submissions
  module GenerateExportFiles
    UnknownFormat = Class.new(StandardError)

    module_function

    def call(submissions, format: :csv, expires_at: nil)
      rows = build_table_rows(submissions, expires_at:)

      if format.to_sym == :csv
        rows_to_csv(rows)
      elsif format.to_sym == :xlsx
        rows_to_xlsx(rows)
      else
        raise UnknownFormat
      end
    end

    def rows_to_xlsx(rows)
      headers = build_headers(rows)

      io = StringIO.new

      Xlsxtream::Workbook.open(io) do |workbook|
        workbook.write_worksheet(Time.current.to_date.to_s) do |sheet|
          sheet << headers.to_a

          rows.each { |row| sheet << extract_columns(row, headers) }
        end
      end

      io.string
    end

    def rows_to_csv(rows)
      headers = build_headers(rows)

      CSVSafe.generate do |csv|
        csv << headers

        rows.each do |row|
          csv << extract_columns(row, headers)
        end
      end
    end

    def build_headers(rows)
      rows.reduce(Set.new) { |acc, row| acc + row.pluck(:name) }
    end

    def extract_columns(row, headers)
      headers.map { |key| row.find { |e| e[:name] == key }&.dig(:value) }
    end

    def build_table_rows(submissions, expires_at: nil)
      submissions.preload(submitters: [{ attachments_attachments: :blob, documents_attachments: :blob }])
                 .find_each.map do |submission|
        if submission.template_page_branching.nil?
          build_submission_row(submission, expires_at:)
        else
          Submission.transaction do
            locked = Submission.lock.find(submission.id)
            raise Branching::InvalidRoute, 'Branching is not configured' if locked.template_page_branching.nil?

            build_submission_row(locked, branched: true, expires_at:)
          end
        end
      end
    end

    def build_submission_row(submission, branched: false, expires_at: nil)
      submission_data = []
      submitters = submission.submitters.to_a
      submitters_count = submitters.size

      submitters.each do |submitter|
        submitter.association(:submission).target = submission if branched
        template_submitters = submission.template_submitters || submission.template.submitters
        submitter_name = template_submitters.find { |s| s['uuid'] == submitter.uuid }['name']
        state = Branching::VisiblePages.call(submitter) if branched

        submission_data += build_submission_data(submitter, submitter_name, submitters_count)

        submission_data += submitter_formatted_fields(submitter, state:, expires_at:).map do |field|
          {
            name: column_name(field[:name], submitter_name, submitters_count),
            value: field[:value]
          }
        end

        next if submitter != submitters.select(&:completed_at?).max_by(&:completed_at)

        if branched
          result = branch_export_result(submitter, expires_at:)
          submission_data << { name: "#{I18n.t('document')} 1", value: result } if result
          next
        end

        submission_data += submitter.documents.map.with_index(1) do |attachment, index|
          {
            name: "#{I18n.t('document')} #{index}",
            value: ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:)
          }
        end
      end

      submission_data
    end

    def build_submission_data(submitter, submitter_name, submitters_count)
      [
        {
          name: column_name(I18n.t('name'), submitter_name, submitters_count),
          value: submitter.name
        },
        {
          name: column_name(I18n.t('email'), submitter_name, submitters_count),
          value: submitter.email
        },
        {
          name: column_name(I18n.t('phone'), submitter_name, submitters_count),
          value: submitter.phone
        },
        {
          name: column_name(I18n.t('status'), submitter_name, submitters_count),
          value: submitter.status
        },
        {
          name: column_name(I18n.t('completed_at'), submitter_name, submitters_count),
          value: submitter.completed_at.to_s
        },
        {
          name: column_name(I18n.t('link'), submitter_name, submitters_count),
          value: submitter.completed_at? ? nil : r.submit_form_url(slug: submitter.slug, **Docuseal.default_url_options)
        }
      ].reject { |e| e[:value].blank? }
    end

    def column_name(name, submitter_name, submitters_count = 1)
      submitters_count > 1 ? "#{submitter_name} - #{name}" : name
    end

    def submitter_formatted_fields(submitter, state: nil, expires_at: nil)
      fields = submitter.submission.template_fields || submitter.submission.template.fields

      template_fields = fields.select { |f| f['submitter_uuid'] == submitter.uuid }

      attachments_index = submitter.attachments.index_by(&:uuid)

      template_field_counters = Hash.new { 0 }
      template_fields.filter_map do |template_field|
        next if state && template_field['areas'].present? && !state['areas_by_field'].key?(template_field['uuid'])

        submitter_value = submitter.values.fetch(template_field['uuid'], nil)
        template_field_type = template_field['type']
        template_field_counters[template_field_type] += 1
        template_field_name = template_field['name'].presence
        template_field_name ||=
          "#{I18n.t("#{template_field_type}_field")} #{template_field_counters[template_field_type]}"

        value =
          if template_field_type.in?(%w[image signature])
            attachment = attachments_index[submitter_value]

            export_attachment_url(submitter, template_field, attachment, state:, expires_at:) if attachment
          elsif template_field_type == 'file'
            Array.wrap(submitter_value).compact_blank.filter_map do |e|
              attachment = attachments_index[e]

              export_attachment_url(submitter, template_field, attachment, state:, expires_at:) if attachment
            end
          else
            submitter_value
          end

        { name: template_field_name, uuid: template_field['uuid'], value: }
      end
    end

    def export_attachment_url(submitter, field, attachment, state:, expires_at:)
      return ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:) unless state

      payload = [submitter.submission_id, submitter.id, field['uuid'], attachment.uuid, expires_at&.to_i]
      token = ApplicationRecord.signed_id_verifier.generate(payload, purpose: :branch_export_attachment)
      r.branch_export_attachment_url(token:, filename: attachment.blob.filename.to_s, **Docuseal.default_url_options)
    end

    # Do not generate a result during export. As in the ordinary export, a
    # link is included only after the selected result has been published.
    def branch_export_result(submitter, expires_at:)
      return unless submitter.submission.branching_locked_route
      return unless LockEvent.exists?(key: "result_attachments:#{submitter.id}", event_name: :complete)

      results = submitter.documents.select do |attachment|
        attachment.metadata['original_uuid'] == Branching::ResultPdf.output_uuid(submitter.submission) &&
          attachment.blob.content_type == 'application/pdf'
      end
      return unless results.one?

      attachment = results.first
      payload = [submitter.submission_id, submitter.id, attachment.uuid, expires_at&.to_i]
      token = ApplicationRecord.signed_id_verifier.generate(payload, purpose: :branch_export_result)
      r.branch_export_result_url(token:, filename: attachment.blob.filename.to_s, **Docuseal.default_url_options)
    end

    def r
      Rails.application.routes.url_helpers
    end
  end
end
