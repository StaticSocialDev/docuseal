# frozen_string_literal: true

require 'set'
require 'stringio'
require_relative 'route'
require_relative 'output_pages'
require_relative 'output_pdf'
require_relative 'matching_page_appearance'
require_relative 'signature_coverage'
require_relative 'document_condition_coverage'

module Branching
  # Check each possible page sequence while creating the frozen request, before
  # invitations are sent. This is a compatibility check, not proof that a PDF
  # contains no hidden data; the branching creation guard remains in place.
  module PdfPreflight
    MAX_RESOLUTIONS = 512

    module_function

    def call(submission, allow_output_overrides: false)
      attachments = submission.schema_documents.preload(:blob, preview_images_attachments: :blob).to_a
      counts = attachments.to_h do |attachment|
        [attachment.uuid, attachment.image? ? 1 : attachment.metadata.dig('pdf', 'number_of_pages')]
      end
      raise InvalidRoute, 'The request has duplicate source documents' unless counts.size == attachments.size

      graph = submission.template_page_branching
      fields = submission.template_fields
      route = Route.new(graph, fields:, documents: counts, allow_output_overrides:)
      paths = resolve_paths(route, fields, graph, counts, allow_output_overrides)
      documents = prepare_documents(submission, attachments)
      appearances = MatchingPageAppearance.new(documents)
      names = attachments.to_h { |attachment| [attachment.uuid, attachment.filename.to_s] }
      paths.each do |pages, output_pages|
        roles = submission.template_submitters.presence || submission.template&.submitters
        SignatureCoverage.call(fields:, roles:, pages:)
        DocumentConditionCoverage.call(fields:, schema: submission.template_schema, pages:, output_pages:)
        OutputPdf.prepare(documents:, pages:, output_pages:)
        appearances.check!(pages, output_pages) if allow_output_overrides
      rescue InvalidRoute => e
        labels = pages.first(5).map { |page| "#{names.fetch(page['attachment_uuid'])} page #{page['page'] + 1}" }
        labels << '…' if pages.size > 5
        raise InvalidRoute, "#{e.message} (route: #{labels.join(', ')})"
      end
      true
    rescue HexaPDF::Error
      raise InvalidRoute, 'A PDF could not be prepared for signing. Check the source file and try again.'
    rescue InvalidRoute => e
      raise InvalidRoute, "Document compatibility check failed: #{e.message}"
    end

    def resolve_paths(route, fields, graph, documents, allow_output_overrides)
      fields_by_id = fields.index_by { |field| field['uuid'] }
      pending = [{}]
      seen_paths = Set.new
      paths = []
      resolutions = 0

      until pending.empty?
        resolutions += 1
        raise InvalidRoute, 'There are too many route combinations to check' if resolutions > MAX_RESOLUTIONS

        answers = pending.pop
        state = route.resolve(answers)
        if (field_id = state['pending_field'])
          fields_by_id.fetch(field_id).fetch('options').each do |option|
            pending << answers.merge(field_id => option.fetch('uuid'))
          end
        else
          pages = state.fetch('pages')
          output_pages = if allow_output_overrides
                           OutputPages.call(graph:, fields:, documents:, answers:).fetch('output_pages')
                         else
                           pages
                         end
          key = [pages, output_pages].map { |list| list.map { |page| [page['attachment_uuid'], page['page']] } }
          next unless seen_paths.add?(key)

          paths << [pages, output_pages]
        end
      end
      paths
    end
    private_class_method :resolve_paths

    def prepare_documents(submission, attachments)
      configs = submission.account.account_configs.where(key: [AccountConfig::FLATTEN_RESULT_PDF_KEY,
                                                               AccountConfig::ROTATE_INCREMENTAL_PDF_KEY]).to_a
      flatten = configs.find { |config| config.key == AccountConfig::FLATTEN_RESULT_PDF_KEY }&.value != false
      incremental = configs.find { |config| config.key == AccountConfig::ROTATE_INCREMENTAL_PDF_KEY }&.value == true

      attachments.to_h do |attachment|
        pdf = if attachment.image?
                Submissions::GenerateResultAttachments.build_pdf_from_image(attachment)
              else
                HexaPDF::Document.new(io: StringIO.new(attachment.download))
              end
        pdf = Submissions::GenerateResultAttachments.maybe_rotate_pdf(pdf, incremental:)
        Submissions::GenerateResultAttachments.maybe_flatten_pdf(pdf) if flatten
        [attachment.uuid, pdf]
      end
    end
    private_class_method :prepare_documents
  end
end
