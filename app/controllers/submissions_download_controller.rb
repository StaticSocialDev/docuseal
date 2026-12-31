# frozen_string_literal: true

require_relative '../../lib/branching/staff_result'

class SubmissionsDownloadController < ApplicationController
  load_and_authorize_resource :submission

  def index
    return branch_index unless @submission.template_page_branching.nil?

    last_submitter = @submission.submitters.where.not(completed_at: nil).order(:completed_at).last

    return head :not_found unless last_submitter

    Submissions::EnsureResultGenerated.call(last_submitter)

    if params[:combined] == 'true'
      url = Submitters.build_combined_url(last_submitter)

      if url
        render json: [url]
      else
        head :not_found
      end
    else
      render json: Submitters.build_document_urls(last_submitter)
    end
  end

  private

  def branch_index
    response.headers['Cache-Control'] = 'private, no-store'
    combined = params[:combined] == 'true'
    Branching::StaffResult.call(@submission, combined:, authorize: lambda { |submission|
      authorize!(:read, submission)
    }) do |_attachment, filename|
      render json: [submission_branch_result_path(@submission, kind: combined ? 'combined' : 'document', filename:)]
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
