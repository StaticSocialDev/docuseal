# frozen_string_literal: true

require_relative '../../lib/branching/route_lock'

class SubmitFormDelegateController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  before_action :load_submitter

  def create
    return redirect_to submit_form_path(@submitter.slug) unless delegable?

    @submitter.account.account_configs.find_by!(key: AccountConfig::ALLOW_TO_DELEGATE_KEY, value: true)

    email = Submissions.normalize_email(params[:email])

    return redirect_to submit_form_path(@submitter.slug) if email.blank? ||
                                                            !email.match?(User::VALIDATE_EMAIL_REGEXP)

    old_slug = @submitter.slug

    if @submitter.submission.template_page_branching.nil?
      ApplicationRecord.transaction { delegate!(email, old_slug) }
    else
      return redirect_to submit_form_path(old_slug) unless delegate_branched(email, old_slug)
    end

    SendSubmitterInvitationEmailJob.perform_async('submitter_id' => @submitter.id)

    redirect_to submit_form_delegated_path(old_slug)
  end

  private

  def delegable?
    !@submitter.declined_at? && !@submitter.completed_at? && !@submitter.submission.archived_at? &&
      !@submitter.submission.expired? && !@submitter.submission.template&.archived_at? && !@submitter.viewer? &&
      Submitters::AuthorizedForForm.call(@submitter, current_user, request, with_order: true)
  end

  def delegate!(email, old_slug)
    @submitter.submitter_versions.create!(slug: old_slug, email: @submitter.email,
                                          name: @submitter.name, phone: @submitter.phone)

    SubmissionEvents.create_with_tracking_data(@submitter, 'delegate_form', request,
                                               { old_email: @submitter.email, email: email })

    @submitter.update!(email: email, phone: nil, name: nil, slug: SecureRandom.base58(14),
                       values: Submitters.fetch_values_for_delegate(@submitter))
  end

  def delegate_branched(email, old_slug)
    @submitter = Branching::RouteLock.with_submitter(@submitter.id) do |signer, _submission|
      @submitter = signer
      raise Branching::InvalidRoute, 'Signer cannot delegate' unless signer.slug == old_slug && delegable?

      signer.account.account_configs.find_by!(key: AccountConfig::ALLOW_TO_DELEGATE_KEY, value: true)
      delegate!(email, old_slug)
      signer
    end
    true
  rescue Branching::InvalidRoute
    false
  end

  def load_submitter
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
  end
end
