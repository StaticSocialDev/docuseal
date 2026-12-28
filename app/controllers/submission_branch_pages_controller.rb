# frozen_string_literal: true

require_relative '../../lib/branching/staff_view'
require_relative '../../lib/branching/page_preview'

class SubmissionBranchPagesController < ApplicationController
  load_and_authorize_resource :submission

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    page_string = params[:page].to_s
    return head :not_found unless page_string.match?(/\A(?:0|[1-9]\d*)\z/)

    @submission.with_lock do
      authorize!(:read, @submission)
      state, = Branching::StaffView.call(@submission)
      page = { 'attachment_uuid' => params[:document_uuid], 'page' => page_string.to_i }
      return head :not_found unless state['pages'].include?(page)

      bytes, content_type = Branching::PagePreview.call(@submission, page)
      return head :not_found unless bytes

      send_data bytes, type: content_type, disposition: 'inline'
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
