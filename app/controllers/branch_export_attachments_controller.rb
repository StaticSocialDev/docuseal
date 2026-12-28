# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class BranchExportAttachmentsController < ApplicationController
  include BranchExportLinkAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    payload = ApplicationRecord.signed_id_verifier.verified(params[:token], purpose: :branch_export_attachment)
    return head :not_found unless payload.is_a?(Array) && payload.size == 5

    submission_id, submitter_id, field_id, attachment_id, expires_at = payload
    return head :not_found unless submission_id.is_a?(Integer) && submitter_id.is_a?(Integer) &&
                                  field_id.is_a?(String) && attachment_id.is_a?(String) &&
                                  (expires_at.nil? || expires_at.is_a?(Integer))

    submission = Submission.find(submission_id)
    submission.with_lock do
      return head :not_found if submission.template_page_branching.nil?

      submitter = submission.submitters.find(submitter_id)
      submitter.association(:submission).target = submission
      authorize_branch_export_link!(submitter, expires_at)
      state = Branching::VisiblePages.call(submitter)
      field = submission.template_fields.find do |item|
        item['uuid'] == field_id && item['submitter_uuid'] == submitter.uuid
      end
      return head :not_found unless field && field['type'].in?(%w[file image signature])
      return head :not_found if field['areas'].present? && !state['areas_by_field'].key?(field_id)
      return head :not_found unless Array.wrap(submitter.values[field_id]).include?(attachment_id)

      attachment = submitter.attachments_attachments.includes(:blob).find_by(uuid: attachment_id)
      return head :not_found unless attachment
      return head :unprocessable_content if FilenameUtils.dangerous_extension(attachment.blob.filename)

      response.headers['Cache-Control'] = 'private, no-store'
      response.headers['X-Content-Type-Options'] = 'nosniff'
      send_data attachment.download, type: attachment.blob.content_type_for_serving,
                                     disposition: 'attachment', filename: attachment.blob.filename.to_s
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
