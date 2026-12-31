# frozen_string_literal: true

require_relative '../../lib/branching/staff_result'

class SubmissionBranchResultController < ApplicationController
  include BranchDownloadAttachmentAccess

  load_and_authorize_resource :submission

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    Branching::StaffResult.call(@submission, combined: params[:kind] == 'combined',
                                             authorize: lambda { |submission|
                                               authorize!(:read, submission)
                                             }) do |attachment, filename|
      authorize_branch_attachment!(attachment)
      send_data attachment.download, type: 'application/pdf', disposition: 'attachment', filename:
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
