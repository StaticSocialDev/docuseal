# frozen_string_literal: true

require_relative '../../lib/branching/staff_view'
require_relative '../../lib/branching/artifact_urls'

class SubmissionsPreviewController < ApplicationController
  include BranchSharedPreviewAccess

  around_action :with_browser_locale
  skip_before_action :authenticate_user!
  skip_authorization_check

  prepend_before_action :maybe_redirect_com, only: %i[show completed]

  TTL = 40.minutes

  def show
    @sig_submitter = Submitter.find_signed(params[:sig], purpose: :download_completed) if params[:sig].present?

    signature_valid =
      if @sig_submitter && @sig_submitter.submission.slug == params[:slug]
        @submission = @sig_submitter.submission

        true
      else
        @sig_submitter = nil
      end

    @submission ||= Submission.find_by!(slug: params[:slug])
    response.headers['Cache-Control'] = 'private, no-store' unless @submission.template_page_branching.nil?
    raise ActionController::RoutingError, I18n.t('not_found') if @submission.account.archived_at?

    if !@submission.completed_at? && !signature_valid &&
       (!current_user || !current_ability.can?(:read, @submission))
      raise ActionController::RoutingError, I18n.t('not_found')
    end

    if use_signature?(@submission) && !signature_valid
      Rollbar.info("TTL: #{@submission.id}") if defined?(Rollbar)

      return redirect_to submissions_preview_completed_path(@submission.slug)
    end

    return show_branched unless @submission.template_page_branching.nil?

    @submission = Submissions.preload_with_pages(@submission)

    render 'submissions/show', layout: 'plain', locals: { is_preview: true }
  end

  def completed
    @submission = Submission.find_by!(slug: params[:submissions_preview_slug])
    response.headers['Cache-Control'] = 'private, no-store' unless @submission.template_page_branching.nil?
    raise ActionController::RoutingError, I18n.t('not_found') if @submission.account.archived_at?

    @template = @submission.template

    render :completed, layout: 'form'
  end

  private

  def show_branched
    response.headers['Cache-Control'] = 'private, no-store'
    @submission.with_lock do
      authorize_branch_shared_preview!(@submission, token: params[:sig])
      @submission = Submissions.preload_with_pages(@submission)
      @branch_state, @branch_values, @branch_pending_owner = Branching::StaffView.call(@submission)
      @branch_fields = @submission.template_fields.filter_map do |field|
        next field if field['areas'].blank?

        areas = @branch_state['areas_by_field'][field['uuid']]
        field.merge('areas' => areas.deep_dup) if areas
      end
      @branch_audit_url = Branching::ArtifactUrls.call(@submission, expires_at: 4.hours.from_now)[:audit]
      @branch_audit_ready = @branch_audit_url.present?
      render 'submissions/show', layout: 'plain', locals: { is_preview: true }
    end
  rescue Branching::InvalidRoute
    head :not_found
  end

  def use_signature?(submission)
    return false if current_user && can?(:read, submission)
    return true if submission.submitters.any? do |e|
      e.preferences['require_phone_2fa'] || e.preferences['require_email_2fa']
    end
    return true if submission.template&.preferences&.dig('require_phone_2fa')
    return true if submission.template&.preferences&.dig('require_email_2fa')

    !submission_valid_ttl?(submission)
  end

  def submission_valid_ttl?(submission)
    last_submitter = submission.submitters.select(&:completed_at?).max_by(&:completed_at)

    last_submitter && last_submitter.completed_at > TTL.ago
  end
end
