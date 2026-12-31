# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'
require_relative '../../lib/branching/result_pdf'

class BranchExportResultsController < ApplicationController
  include BranchExportLinkAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    payload = ApplicationRecord.signed_id_verifier.verified(params[:token], purpose: :branch_export_result)
    return head :not_found unless payload.is_a?(Array) && payload.size == 4

    submission_id, submitter_id, attachment_id, expires_at = payload
    return head :not_found unless submission_id.is_a?(Integer) && submitter_id.is_a?(Integer) &&
                                  attachment_id.is_a?(String) && (expires_at.nil? || expires_at.is_a?(Integer))

    submission = Submission.find(submission_id)
    submission.with_lock do
      return head :not_found if submission.template_page_branching.nil? || submission.branching_locked_route.nil?

      submitter = submission.submitters.find(submitter_id)
      submitter.association(:submission).target = submission
      authorize_branch_export_link!(submitter, expires_at)
      return head :not_found unless submitter.completed_at?
      return head :not_found if Branching::VisiblePages.call(submitter)['pending_field']
      return head :not_found unless LockEvent.exists?(key: "result_attachments:#{submitter.id}", event_name: :complete)

      attachment = submitter.documents_attachments.includes(:blob).find_by(uuid: attachment_id)
      return head :not_found unless attachment && attachment.blob.content_type == 'application/pdf' &&
                                    attachment.metadata['original_uuid'] == Branching::ResultPdf.output_uuid(submission)

      response.headers['Cache-Control'] = 'private, no-store'
      response.headers['X-Content-Type-Options'] = 'nosniff'
      send_data attachment.download, type: 'application/pdf', disposition: 'attachment',
                                     filename: attachment.blob.filename.to_s
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
