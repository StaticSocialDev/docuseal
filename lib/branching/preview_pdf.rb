# frozen_string_literal: true

require_relative 'staff_view'
require_relative 'output_pdf'
require_relative 'result_pdf'
require_relative 'source_documents'

module Branching
  # A preview is mutable until signing completes. Prepare it without holding
  # the submission lock, then discard it if its route or inputs changed.
  module PreviewPdf
    CONFIG_KEYS = [AccountConfig::FLATTEN_RESULT_PDF_KEY, AccountConfig::WITH_SIGNATURE_ID,
                   AccountConfig::WITH_SUBMITTER_TIMEZONE_KEY, AccountConfig::WITH_TIMESTAMP_SECONDS_KEY,
                   AccountConfig::ROTATE_INCREMENTAL_PDF_KEY, AccountConfig::WITH_FILE_LINKS_KEY,
                   AccountConfig::WITH_SIGNATURE_ID_REASON_KEY, AccountConfig::WITH_SIGNATURE_ID_COMPLETED_AT_KEY,
                   AccountConfig::DOWNLOAD_LINKS_EXPIRE_KEY].freeze

    module_function

    def call(submission, authorize:)
      4.times do
        snapshot = submission.with_lock { capture(submission, authorize:) }
        bytes = render_preview(snapshot)
        ready = submission.with_lock do
          current = capture(submission, authorize:)
          next false unless current[:inputs] == snapshot[:inputs]

          yield bytes
          true
        end
        return if ready
      end
      raise InvalidRoute, 'The preview changed while it was prepared'
    end

    def capture(submission, authorize:)
      authorize.call(submission)
      raise InvalidRoute, 'Branching is not configured' if submission.template_page_branching.nil?
      raise InvalidRoute, 'The request has already completed' if submission.completed_at?

      state, = StaffView.call(submission)
      pages = state.fetch('pages').deep_dup
      output_pages = state.fetch('output_pages', pages).deep_dup
      raise InvalidRoute, 'No pages are available' if pages.empty?

      signers = submission.submitters.preload(attachments_attachments: :blob).order(:id).to_a
      signers.each { |signer| signer.association(:submission).target = submission }
      docs = SourceDocuments.call(submission)
      account = submission.account.reload
      config = account.account_configs.where(key: CONFIG_KEYS).pluck(:key, :value).to_h
      inputs = preview_inputs(submission, pages, output_pages, docs, account, config, signers)
      source_ids = OutputPdf.source_ids(pages, output_pages)
      raise InvalidRoute, 'A selected source document is unavailable' unless (source_ids - docs.map(&:uuid)).empty?

      { submission:, pages:, output_pages:, signers:, config:, inputs:, source_ids: }
    end
    private_class_method :capture

    def preview_inputs(submission, pages, output_pages, docs, account, config, signers)
      {
        pages:, output_pages:, route: submission.template_page_branching.deep_dup,
        fields: submission.template_fields.deep_dup,
        schema: submission.template_schema.deep_dup, locked_route: submission.branching_locked_route&.deep_dup,
        documents: docs.map { |doc| [doc.id, doc.uuid, doc.blob_id, doc.metadata] }, configs: config.deep_dup,
        account: account.attributes.deep_dup,
        signers: signers.map do |signer|
          [signer.id, signer.uuid, signer.values.deep_dup, signer.completed_at, signer.name, signer.email,
           signer.timezone, signer.metadata.deep_dup,
           signer.attachments.map { |attachment| [attachment.id, attachment.uuid, attachment.blob_id] }]
        end
      }
    end
    private_class_method :preview_inputs

    def render_preview(snapshot)
      submission = snapshot[:submission]
      account = submission.account
      config = snapshot[:config]
      flatten = config[AccountConfig::FLATTEN_RESULT_PDF_KEY] != false
      latest = snapshot[:signers].select(&:completed_at?).max_by { |signer| [signer.completed_at, signer.id] }

      pdf = build_preview_pdf(snapshot, latest, flatten)
      raise InvalidRoute, 'The selected preview page count changed' unless pdf.pages.size == snapshot[:pages].size

      pdf.config['font.on_missing_glyph'] = Submissions::GenerateResultAttachments.method(:on_missing_glyph).to_proc
      page_map = OutputPdf.field_page_map(snapshot[:pages], snapshot[:output_pages])
      file_links = config[AccountConfig::WITH_FILE_LINKS_KEY] == true
      snapshot[:signers].reject(&:completed_at?).each_with_index do |signer, index|
        Submissions::GenerateResultAttachments.fill_submitter_fields(
          signer, account, { ResultPdf::KEY => pdf },
          branch_page_map: page_map, is_flatten: flatten,
          with_headings: index.zero?, with_signature_id: config[AccountConfig::WITH_SIGNATURE_ID] == true,
          with_submitter_timezone: config[AccountConfig::WITH_SUBMITTER_TIMEZONE_KEY] == true,
          with_timestamp_seconds: config[AccountConfig::WITH_TIMESTAMP_SECONDS_KEY] == true,
          with_signature_id_reason: config[AccountConfig::WITH_SIGNATURE_ID_REASON_KEY] != false,
          with_signature_id_completed_at: config[AccountConfig::WITH_SIGNATURE_ID_COMPLETED_AT_KEY] == true,
          with_file_links: file_links, file_links_expire_at: file_links ? Accounts.link_expires_at(account) : nil
        )
      end
      output = StringIO.new
      begin
        pdf.write(output, incremental: true, validate: false)
      rescue HexaPDF::MalformedPDFError
        raise InvalidRoute, 'The previous signed PDF cannot be preserved in a preview' if latest

        output = StringIO.new
        pdf.write(output, incremental: false, validate: false)
      end
      output.string
    end
    private_class_method :render_preview

    def build_preview_pdf(snapshot, latest, flatten)
      submission = snapshot[:submission]
      config = snapshot[:config]
      if latest
        documents = Submissions::EnsureResultGenerated.call(latest).to_a
        unless documents.one? && documents.first.metadata['original_uuid'] == ResultPdf.output_uuid(submission)
          raise InvalidRoute, 'The selected signed result is unavailable'
        end

        HexaPDF::Document.new(io: StringIO.new(documents.first.download))
      else
        ids = snapshot[:source_ids]
        documents = Submissions::GenerateResultAttachments.build_pdfs_index(
          submission, flatten:, incremental: config[AccountConfig::ROTATE_INCREMENTAL_PDF_KEY] == true,
                      source_only: true, allowed_document_uuids: ids
        )
        raise InvalidRoute, 'A source document is unavailable' unless documents.size == ids.size

        OutputPdf.prepare(documents:, pages: snapshot[:pages], output_pages: snapshot[:output_pages],
                          preserve_forms: !flatten).first
      end
    end
    private_class_method :build_preview_pdf
  end
end
