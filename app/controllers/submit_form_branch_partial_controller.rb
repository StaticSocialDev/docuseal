# frozen_string_literal: true

require_relative '../../lib/branching/partial_result'

class SubmitFormBranchPartialController < ApplicationController
  include BranchPartialAccess
  include BranchDownloadAttachmentAccess

  skip_before_action :authenticate_user!
  skip_authorization_check

  def show
    response.headers['Cache-Control'] = 'private, no-store'
    response.headers['X-Content-Type-Options'] = 'nosniff'
    signer = Submitter.find_by!(slug: params[:submit_form_slug])
    Branching::PartialResult.call(signer.submission, signer_id: signer.id, slug: signer.slug,
                                                     authorize: lambda { |submission, current|
                                                       authorize_branch_partial!(submission, current,
                                                                                 grant: params[:grant])
                                                     }) do |bytes, attachments|
      Array(attachments).each { |attachment| authorize_branch_attachment!(attachment) }
      send_data bytes, type: 'application/pdf', disposition: 'attachment', filename: params[:filename]
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
