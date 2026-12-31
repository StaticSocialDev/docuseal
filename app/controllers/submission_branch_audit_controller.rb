# frozen_string_literal: true

require_relative '../../lib/branching/staff_view'

class SubmissionBranchAuditController < ApplicationController
  load_and_authorize_resource :submission

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'

    @submission.with_lock do
      authorize!(:read, @submission)
      return head :not_found if @submission.template_page_branching.nil? || !@submission.completed_at? ||
                                @submission.branching_locked_route.nil?

      state, = Branching::StaffView.call(@submission)
      return head :not_found if state['pending_field']
      return head :not_found unless LockEvent.exists?(key: "audit_trail:#{@submission.id}", event_name: :complete)

      audit = @submission.audit_trail_attachment
      return head :not_found unless audit && audit.blob.content_type == 'application/pdf'

      send_data audit.download, type: 'application/pdf', disposition: 'inline', filename: audit.filename.to_s
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
