# frozen_string_literal: true

require_relative '../../lib/branching/staff_view'

class SubmissionDocumentsMetadataController < ApplicationController
  load_and_authorize_resource :submission

  def index
    return render_branch_metadata unless @submission.template_page_branching.nil?

    text_runs = @submission.schema_documents.preload(:blob).to_h do |document|
      [
        document.uuid,
        DocumentMetadatas.find_or_create_for_document(document, account_id: @submission.account_id).text_runs
      ]
    end

    render json: { text_runs: }
  end

  private

  def render_branch_metadata
    response.headers['Cache-Control'] = 'private, no-store'
    @submission.with_lock do
      authorize!(:read, @submission)
      state, = Branching::StaffView.call(@submission)
      pages = state['pages'].group_by { |page| page['attachment_uuid'] }
      documents = @submission.schema_documents.where(uuid: pages.keys).preload(:blob)
      text_runs = documents.to_h do |document|
        allowed = pages.fetch(document.uuid).map { |page| page['page'].to_s }.to_set
        runs = DocumentMetadatas.find_or_create_for_document(document, account_id: @submission.account_id).text_runs
        [document.uuid, runs.select { |index, _| allowed.include?(index.to_s) }]
      end
      render json: { text_runs: }
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
