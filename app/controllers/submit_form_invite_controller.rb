# frozen_string_literal: true

require_relative '../../lib/branching/route_lock'

class SubmitFormInviteController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  def create
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])

    return create_branched unless @submitter.submission.template_page_branching.nil?
    return head :unprocessable_content unless can_invite?(@submitter)

    invite_submitters = filter_invite_submitters(@submitter, 'invite_by_uuid')
    optional_invite_submitters = filter_invite_submitters(@submitter, 'optional_invite_by_uuid')

    ApplicationRecord.transaction do
      (invite_submitters + optional_invite_submitters).each do |item|
        attrs = submitters_attributes.find { |e| e[:uuid] == item['uuid'] }

        next unless attrs
        next if attrs[:email].blank?

        email = Submissions.normalize_email(attrs[:email])

        @submitter.submission.submitters.create!(uuid: attrs[:uuid], email:, account_id: @submitter.account_id)

        SubmissionEvents.create_with_tracking_data(@submitter, 'invite_party', request, { uuid: attrs[:uuid] })
      end

      @submitter.submission.update!(submitters_order: :preserved)
    end

    @submitter.submission.submitters.reload

    if invite_submitters.all? { |s| @submitter.submission.submitters.any? { |e| e.uuid == s['uuid'] } }
      Submitters::SubmitValues.call(@submitter, ActionController::Parameters.new(completed: 'true'), request)

      head :ok
    else
      head :unprocessable_content
    end
  end

  private

  def create_branched
    required_roles = []
    @submitter = Branching::RouteLock.with_submitter(@submitter.id) do |signer, submission|
      signer.association(:submission).target = submission
      unless signer.slug == params[:submit_form_slug] && can_invite?(signer)
        raise Branching::InvalidRoute,
              'Signer cannot invite'
      end

      @submitter = signer
      submission.submitters.reload
      required_roles = filter_invite_submitters(signer, 'invite_by_uuid')
      optional_roles = filter_invite_submitters(signer, 'optional_invite_by_uuid')

      (required_roles + optional_roles).each do |item|
        attrs = submitters_attributes.find { |entry| entry[:uuid] == item['uuid'] }
        next unless attrs && attrs[:email].present?

        email = Submissions.normalize_email(attrs[:email])
        submission.submitters.create!(uuid: attrs[:uuid], email: email, account_id: signer.account_id)
        SubmissionEvents.create_with_tracking_data(signer, 'invite_party', request, { uuid: attrs[:uuid] })
      end

      submission.update!(submitters_order: :preserved)
      signer
    end

    @submitter.submission.submitters.reload
    all_invited = required_roles.all? do |role|
      @submitter.submission.submitters.any? { |signer| signer.uuid == role['uuid'] }
    end
    return head :unprocessable_content unless all_invited

    Submitters::SubmitValues.call(@submitter, ActionController::Parameters.new(completed: 'true'), request)
    head :ok
  rescue Submitters::SubmitValues::RequiredFieldError => e
    render json: { field_uuid: e.message }, status: :unprocessable_content
  rescue Submitters::SubmitValues::CompletionPending => e
    render json: { error: e.message }, status: :internal_server_error
  rescue Submitters::SubmitValues::ValidationError, Branching::InvalidRoute => e
    render json: { error: e.message }, status: :unprocessable_content
  end

  def can_invite?(submitter)
    !submitter.declined_at? &&
      !submitter.completed_at? &&
      !submitter.submission.archived_at? &&
      !submitter.submission.expired? &&
      !submitter.submission.template&.archived_at? &&
      !submitter.viewer? &&
      Submitters::AuthorizedForForm.call(submitter, current_user, request, with_order: true)
  end

  def filter_invite_submitters(submitter, key = 'invite_by_uuid')
    (submitter.submission.template_submitters || submitter.submission.template.submitters).select do |s|
      s[key] == submitter.uuid && submitter.submission.submitters.none? { |e| e.uuid == s['uuid'] }
    end
  end

  def submitters_attributes
    params.require(:submission).permit(submitters: [%i[uuid email]]).fetch(:submitters, [])
  end
end
