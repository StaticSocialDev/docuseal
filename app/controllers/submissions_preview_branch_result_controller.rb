# frozen_string_literal: true

require_relative '../../lib/branching/staff_result'

class SubmissionsPreviewBranchResultController < ApplicationController
  include BranchSharedPreviewAccess
  include BranchDownloadAttachmentAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    submission = Submission.find_by!(slug: params[:submissions_preview_slug])
    authorize_link = ->(current) { authorize_branch_shared_download!(current, grant: params[:grant]) }
    Branching::StaffResult.call(submission, combined: params[:kind] == 'combined',
                                            authorize: authorize_link) do |attachment, filename|
      authorize_branch_attachment!(attachment)
      send_data attachment.download, type: 'application/pdf', disposition: 'attachment', filename:
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
