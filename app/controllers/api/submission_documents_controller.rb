# frozen_string_literal: true

require_relative '../../../lib/branching/staff_result'
require_relative '../../../lib/branching/staff_view'

module Api
  class SubmissionDocumentsController < ApiBaseController
    load_and_authorize_resource :submission

    def index
      return branch_index unless @submission.template_page_branching.nil?

      is_merge = params[:merge] == 'true' &&
                 (@submission.schema_documents || @submission.template.schema_documents).size > 1

      documents =
        if @submission.completed_at?
          build_completed_documents(@submission, merge: is_merge)
        else
          build_preview_documents(@submission, merge: is_merge)
        end

      ActiveRecord::Associations::Preloader.new(records: documents, associations: [:blob]).call

      expires_at = Accounts.link_expires_at(current_account)

      render json: {
        id: @submission.id,
        documents: documents.map do |attachment|
          { name: FilenameUtils.basename(attachment.blob[:filename]), url: ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:) }
        end
      }
    end

    private

    def branch_index
      response.headers['Cache-Control'] = 'private, no-store'
      return branch_preview_index unless @submission.completed_at?

      authorize_completed = lambda do |submission|
        authorize!(:read, submission)
        raise Branching::InvalidRoute, 'The completed document is unavailable' unless submission.completed_at?
      end
      Branching::StaffResult.call(@submission, combined: false,
                                               authorize: authorize_completed) do |attachment, _filename|
        expires_at = Accounts.link_expires_at(current_account)
        render json: { id: @submission.id, documents: [
          { name: FilenameUtils.basename(attachment.blob[:filename]),
            url: ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:) }
        ] }
      end
    rescue Branching::InvalidRoute
      head :not_found
    end

    def branch_preview_index
      @submission.with_lock do
        authorize!(:read, @submission)
        state, = Branching::StaffView.call(@submission)
        raise Branching::InvalidRoute, 'No pages are available' if state['pages'].empty?

        expires_at = Accounts.link_expires_at(current_account)
        token = ApplicationRecord.signed_id_verifier.generate([@submission.id, 'branch_preview',
                                                               expires_at&.to_i].compact)
        name = "#{@submission.name.presence || @submission.template&.name.presence || 'Document'}.pdf".tr('/', '-')
        url = Rails.application.routes.url_helpers.api_branch_preview_document_url(
          signed_uuid: token, filename: name, **Docuseal.default_url_options
        )
        render json: { id: @submission.id, documents: [{ name: FilenameUtils.basename(name), url: }] }
      end
    end

    def build_completed_documents(submission, merge: false)
      last_submitter = submission.submitters.select(&:completed_at?).max_by(&:completed_at)

      if merge
        if submission.merged_document_attachment.blank?
          submission.merged_document_attachment =
            Submissions::GenerateCombinedAttachment.call(last_submitter, with_audit: false)
        end

        [submission.merged_document_attachment]
      else
        if last_submitter.documents_attachments.blank?
          last_submitter.documents_attachments = Submissions::EnsureResultGenerated.call(last_submitter)
        end

        last_submitter.documents_attachments
      end
    end

    def build_preview_documents(submission, merge: false)
      values_hash = Submissions::GeneratePreviewAttachments.build_values_hash(submission)

      if merge
        if submission.preview_merged_document_attachment.present? &&
           submission.preview_merged_document_attachment.metadata['values_hash'] == values_hash
          [submission.preview_merged_document_attachment]
        else
          ApplicationRecord.no_touching { submission.preview_merged_document_attachment&.destroy }

          Submissions::GeneratePreviewAttachments.call(submission, values_hash:, merge: true)
        end
      elsif submission.preview_documents.present? &&
            submission.preview_documents.all? { |s| s.metadata['values_hash'] == values_hash }
        submission.preview_documents
      else
        ApplicationRecord.no_touching do
          submission.preview_documents.each(&:destroy)
        end

        Submissions::GeneratePreviewAttachments.call(submission, values_hash:)
      end
    end
  end
end
