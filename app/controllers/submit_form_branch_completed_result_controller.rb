# frozen_string_literal: true

require_relative '../../lib/branching/staff_result'

class SubmitFormBranchCompletedResultController < ApplicationController
  include BranchCompletedResultAccess
  include BranchDownloadAttachmentAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    signer = Submitter.find_by!(slug: params[:submit_form_slug])
    slug = signer.slug
    token = params[:token]
    grant = params[:grant]
    Branching::StaffResult.call(signer.submission, combined: params[:kind] == 'combined',
                                                   authorize: lambda { |submission|
                                                     authorize_branch_completed_result!(submission, slug:, token:,
                                                                                                    grant:)
                                                   }) do |attachment, filename|
      authorize_branch_attachment!(attachment)
      send_data attachment.download, type: 'application/pdf', disposition: 'attachment', filename:
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
