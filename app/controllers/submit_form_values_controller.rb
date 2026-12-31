# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class SubmitFormValuesController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  def index
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
    response.headers['Cache-Control'] = 'private, no-store' unless @submitter.submission.template_page_branching.nil?

    return render json: {} if @submitter.completed_at? ||
                              @submitter.declined_at? ||
                              @submitter.submission.template&.archived_at? ||
                              @submitter.submission.archived_at? ||
                              @submitter.submission.expired? ||
                              !Submitters::AuthorizedForForm.call(@submitter, current_user, request)

    return render_branch_value unless @submitter.submission.template_page_branching.nil?

    value = @submitter.values[params['field_uuid']]
    attachment = @submitter.attachments.where(created_at: params[:after]..).find_by(uuid: value) if value.present?

    render json: {
      value:,
      attachment: attachment&.as_json(only: %i[uuid created_at], methods: %i[url filename content_type])
    }
  end

  private

  def render_branch_value
    submission = @submitter.submission
    submission.with_lock do
      @submitter.reload
      @submitter.association(:submission).target = submission
      return head :not_found if @submitter.completed_at? || @submitter.declined_at? || submission.completed_at? ||
                                submission.archived_at? || submission.expired? || submission.template&.archived_at? ||
                                @submitter.account.archived_at? ||
                                !Submitters::AuthorizedForForm.call(@submitter, current_user, request)

      state = Branching::VisiblePages.call(@submitter)
      field = submission.template_fields.find { |item| item['uuid'] == params['field_uuid'] }
      return head :not_found unless field && field['submitter_uuid'] == @submitter.uuid &&
                                    (field['areas'].blank? || state['areas_by_field'].key?(field['uuid']))

      value = @submitter.values[field['uuid']]
      attachment = @submitter.attachments.where(created_at: params[:after]..).find_by(uuid: value) if value.present?
      render json: { value:,
                     attachment: attachment&.as_json(only: %i[uuid created_at],
                                                     methods: %i[
                                                       url filename content_type
                                                     ]) }
    end
  rescue Branching::InvalidRoute
    head :not_found
  end
end
