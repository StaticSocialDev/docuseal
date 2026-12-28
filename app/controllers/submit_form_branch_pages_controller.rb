# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class SubmitFormBranchPagesController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check
  before_action :prevent_page_caching

  def show
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
    submission = @submitter.submission
    page_string = params[:page].to_s
    return head :not_found unless page_string.match?(/\A(?:0|[1-9]\d*)\z/)

    submission.with_lock do
      @submitter.reload
      @submitter.association(:submission).target = submission
      return head :not_found unless authorized_submitter?(@submitter)

      page = { 'attachment_uuid' => params[:document_uuid], 'page' => page_string.to_i }
      return head :not_found unless Branching::VisiblePages.call(@submitter)['pages'].include?(page)

      document = submission.branching_source_documents_attachments.preload(:blob).find_by(uuid: page['attachment_uuid'])
      return head :not_found unless document

      preview = document.preview_images_attachments.joins(:blob)
                        .find_by(active_storage_blobs: { filename: ["#{page['page']}.png", "#{page['page']}.jpg"] })
      if preview.nil? && document.content_type == 'application/pdf'
        preview = document.blob.open do |file|
          Templates::ProcessDocument.generate_pdf_preview_from_io(document, file, page['page'])
        end
      end
      return head :not_found unless preview && %w[image/png image/jpeg].include?(preview.content_type)

      send_data preview.download, type: preview.content_type, disposition: 'inline'
    end
  rescue Branching::InvalidRoute
    head :not_found
  end

  private

  def prevent_page_caching
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
  end

  def authorized_submitter?(submitter)
    !submitter.declined_at? && !submitter.completed_at? && !submitter.submission.archived_at? &&
      !submitter.submission.completed_at? && !submitter.submission.expired? &&
      !submitter.submission.template&.archived_at? && !submitter.account.archived_at? &&
      Submitters::AuthorizedForForm.call(submitter, current_user, request, with_order: true)
  end
end
