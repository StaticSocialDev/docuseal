# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class SubmitFormDownloadController < ApplicationController
  include BranchPartialAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  FILES_TTL = 5.minutes

  def index
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])

    return branch_index unless @submitter.submission.template_page_branching.nil?
    return redirect_to submit_form_documents_path(@submitter.slug) if @submitter.completed_at?

    return head :unprocessable_content if @submitter.declined_at? ||
                                          @submitter.submission.archived_at? ||
                                          @submitter.submission.expired? ||
                                          @submitter.submission.completed_at? ||
                                          @submitter.submission.template&.archived_at? ||
                                          AccountConfig.exists?(account_id: @submitter.account_id,
                                                                key: AccountConfig::ALLOW_TO_PARTIAL_DOWNLOAD_KEY,
                                                                value: false) ||
                                          !Submitters::AuthorizedForForm.call(@submitter, current_user, request,
                                                                              with_order: true)

    last_completed_submitter = @submitter.submission.submitters
                                         .where.not(id: @submitter.id)
                                         .where.not(completed_at: nil)
                                         .max_by(&:completed_at)

    attachments =
      if last_completed_submitter
        Submitters.select_attachments_for_download(last_completed_submitter)
      else
        @submitter.submission.schema_documents.preload(:blob)
      end

    urls = attachments.map do |attachment|
      ActiveStorage::Blob.proxy_path(attachment.blob, expires_at: FILES_TTL.from_now.to_i)
    end

    render json: urls
  end

  private

  def branch_index
    response.headers['Cache-Control'] = 'private, no-store'
    submission = @submitter.submission
    submission.with_lock do
      signer = submission.submitters.find_by(id: @submitter.id, slug: params[:submit_form_slug])
      raise Branching::InvalidRoute, 'The signer is unavailable' unless signer
      return redirect_to submit_form_documents_path(signer.slug) if signer.completed_at?

      authorize_branch_partial!(submission, signer)
      state = Branching::VisiblePages.call(signer)
      raise Branching::InvalidRoute, 'No pages are available' if state['pages'].empty?

      grant = signer.signed_id(expires_in: FILES_TTL, purpose: :branch_partial_file)
      name = (submission.name.presence || submission.template&.name.presence || 'document').tr('/', '-')
      render json: [submit_form_branch_partial_path(signer.slug, grant:, filename: "#{name}.pdf")]
    end
  rescue Branching::InvalidRoute
    head :unprocessable_content
  end
end
