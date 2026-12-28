# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class SubmitFormMetadataController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  def index
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
    submission = @submitter.submission
    response.headers['Cache-Control'] = 'private, no-store' unless submission.template_page_branching.nil?

    return head :not_found unless authorized_submitter?(@submitter)

    return render_branch_metadata(submission) unless submission.template_page_branching.nil?

    values = submission.submitters.reduce({}) { |acc, sub| acc.merge(sub.values) }
    schema = Submissions.filtered_conditions_schema(submission, values:, include_submitter_uuid: @submitter.uuid)

    documents = schema.filter_map do |item|
      submission.schema_documents.find { |a| a.uuid == item['attachment_uuid'] }
    end

    ActiveRecord::Associations::Preloader.new(records: documents, associations: :blob).call

    text_runs = documents.to_h do |document|
      [
        document.uuid,
        DocumentMetadatas.find_or_create_for_document(document, account_id: submission.account_id).text_runs
      ]
    end

    render json: { text_runs: }
  end

  private

  def render_branch_metadata(submission)
    submission.with_lock do
      @submitter.reload
      @submitter.association(:submission).target = submission
      return head :not_found unless authorized_submitter?(@submitter)

      pages = Branching::VisiblePages.call(@submitter)['pages'].group_by { |page| page['attachment_uuid'] }
      documents = submission.schema_documents.where(uuid: pages.keys).preload(:blob)
      text_runs = documents.to_h do |document|
        allowed = pages.fetch(document.uuid).map { |page| page['page'].to_s }.to_set
        runs = DocumentMetadatas.find_or_create_for_document(document, account_id: submission.account_id).text_runs
        [document.uuid, runs.select { |index, _| allowed.include?(index.to_s) }]
      end
      render json: { text_runs: }
    end
  rescue Branching::InvalidRoute
    head :not_found
  end

  def authorized_submitter?(submitter)
    !submitter.declined_at? &&
      !submitter.completed_at? &&
      !submitter.submission.archived_at? &&
      !submitter.submission.completed_at? &&
      !submitter.submission.expired? &&
      !submitter.submission.template&.archived_at? &&
      !submitter.account.archived_at? &&
      Submitters::AuthorizedForForm.call(submitter, current_user, request, with_order: true)
  end
end
