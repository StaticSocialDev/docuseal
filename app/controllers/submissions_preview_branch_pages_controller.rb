# frozen_string_literal: true

require_relative '../../lib/branching/staff_view'
require_relative '../../lib/branching/page_preview'

class SubmissionsPreviewBranchPagesController < ApplicationController
  include BranchSharedPreviewAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    return head :not_found unless params[:page].to_s.match?(/\A(?:0|[1-9]\d*)\z/)

    submission = Submission.find_by!(slug: params[:submissions_preview_slug])
    submission.with_lock do
      authorize_branch_shared_preview!(submission, token: params[:sig])
      state, = Branching::StaffView.call(submission)
      page = { 'attachment_uuid' => params[:document_uuid], 'page' => params[:page].to_i }
      return head :not_found unless state['pages'].include?(page)

      bytes, content_type = Branching::PagePreview.call(submission, page)
      return head :not_found unless bytes

      send_data bytes, type: content_type, disposition: 'inline'
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
