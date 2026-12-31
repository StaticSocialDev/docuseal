# frozen_string_literal: true

require_relative '../../lib/branching/visible_pages'

class SubmitFormController < ApplicationController
  layout 'form'

  around_action :with_browser_locale, only: %i[show completed success delegated]
  skip_before_action :authenticate_user!
  skip_authorization_check

  before_action :load_submitter, only: %i[show update completed]
  before_action :maybe_render_not_found_for_search_bot, only: %i[show completed]
  before_action :maybe_redirect_delegated, only: %i[show completed]
  before_action :maybe_render_locked_page, only: :show
  before_action :maybe_require_link_2fa, only: %i[show]

  CONFIG_KEYS = [].freeze

  def show
    submission = @submitter.submission
    response.headers['Cache-Control'] = 'private, no-store' unless submission.template_page_branching.nil?

    return render :email_2fa unless Submitters::AuthorizedForForm.pass_email_2fa?(@submitter, request)

    if @submitter.completed_at? || submission.completed_at?
      return redirect_to submit_form_completed_path(@submitter.slug, lang:)
    end

    @form_configs = Submitters::FormConfigs.call(@submitter, CONFIG_KEYS)

    return render :awaiting if (@form_configs[:enforce_signing_order] ||
                                submission.template&.preferences&.dig('submitters_order') == 'preserved') &&
                               !Submitters.current_submitter_order?(@submitter)

    Submissions.preload_with_pages(submission)

    @attachments_index = build_attachments_index(submission) if submission.template_page_branching.nil?

    if current_user && current_user.email == @submitter.email
      @current_user_data = current_user.as_json(only: %i[first_name last_name], methods: %i[full_name])

      initials = UserConfigs.load_initials(current_user)

      @prefill_initials = Submitters.build_prefill_attachment_data(@submitter, initials) if initials
    end

    if @form_configs[:prefill_signature]
      signature = UserConfigs.load_signature(current_user) ||
                  Submitters::FindRememberedSignature.call(@submitter, params, cookies)

      @prefill_signature = Submitters.build_prefill_attachment_data(@submitter, signature) if signature
    end

    return if submission.template_page_branching.nil?

    render_branched_form(submission)
  rescue Branching::InvalidRoute
    head :not_found
  end

  def render_branched_form(submission)
    submission.with_lock do
      @submitter.reload
      @submitter.association(:submission).target = submission
      return head :not_found unless branch_signer_allowed?(@submitter)

      @attachments_index = build_attachments_index(submission)
      @branch_state = Branching::VisiblePages.call(@submitter)
      @branch_values = Branching::VisibleValues.call(submission, @branch_state)
      anchor_ids = submission.template_page_branching.fetch('nodes').values.filter_map do |node|
        node['field_uuid'] if node['type'] == 'choice'
      end
      @branch_fields = Submissions.filtered_conditions_fields(@submitter, values: @branch_values).filter_map do |field|
        field = field.merge('required' => true) if anchor_ids.include?(field['uuid'])
        field = branch_client_conditions(field, @branch_state, @branch_values, submission.fields_uuid_index)
        next field if field['areas'].blank?

        areas = @branch_state['areas_by_field'][field['uuid']]
        field.merge('areas' => areas) if areas.present?
      end
      page_order = @branch_state['pages'].each_with_index.to_h do |page, index|
        [[page['attachment_uuid'], page['page']], index]
      end
      @branch_fields = @branch_fields.each_with_index.sort_by do |field, original_index|
        positions = Array(field['areas']).filter_map { |area| page_order[[area['attachment_uuid'], area['page']]] }
        [positions.min || page_order.size, original_index]
      end.map(&:first)
      @branch_anchor_ids = anchor_ids & @branch_fields.pluck('uuid')
      render :show
    end
  end
  private :render_branched_form

  def update
    unless Submitters::AuthorizedForForm.call(@submitter, current_user, request, with_order: with_order(@submitter))
      return render json: { error: I18n.t('verification_required_refresh_the_page_and_pass_2fa') },
                    status: :unprocessable_content
    end

    if @submitter.completed_at?
      return render json: { error: I18n.t('form_has_been_completed_already') }, status: :unprocessable_content
    end

    if @submitter.submission.template&.archived_at? || @submitter.submission.archived_at?
      return render json: { error: I18n.t('form_has_been_archived') }, status: :unprocessable_content
    end

    if @submitter.submission.expired?
      return render json: { error: I18n.t('form_has_been_expired') }, status: :unprocessable_content
    end

    if @submitter.declined_at?
      return render json: { error: I18n.t('form_has_been_declined') },
                    status: :unprocessable_content
    end

    if @submitter.viewer?
      Rollbar.warning("Submit viewer: #{@submitter.id}") if defined?(Rollbar)

      return render json: { error: I18n.t('form_is_view_only') }, status: :unprocessable_content
    end

    updated_submitter = Submitters::SubmitValues.call(@submitter, params, request)
    response.headers['X-Branch-Refresh'] = '1' if updated_submitter.branching_refresh

    head :ok
  rescue Submitters::SubmitValues::RequiredFieldError => e
    Rollbar.warning("Required field #{@submitter.id}: #{e.message}") if defined?(Rollbar)

    render json: { field_uuid: e.message }, status: :unprocessable_content
  rescue Submitters::SubmitValues::CompletionPending => e
    render json: { error: e.message }, status: :internal_server_error
  rescue Submitters::SubmitValues::ValidationError, Branching::InvalidRoute => e
    Rollbar.warning("Validation error #{@submitter.id}: #{e.message}") if defined?(Rollbar)

    render json: { error: e.message }, status: :unprocessable_content
  end

  def completed
    raise ActionController::RoutingError, I18n.t('not_found') if @submitter.account.archived_at?

    return if Submitters::AuthorizedForForm.call(@submitter, current_user, request)

    redirect_to submit_form_path(params[:submit_form_slug], lang:)
  end

  def success; end

  def delegated
    submitter_version = SubmitterVersion.find_by!(slug: params[:slug] || params[:submit_form_slug])

    @submitter = submitter_version.submitter

    maybe_render_locked_page
  end

  private

  # The browser cannot evaluate a condition against a field on an excluded
  # page because that field and its answer are not sent to it. Replace only
  # those conditions with the server's selected-path result, preserving ORs.
  def branch_client_conditions(field, state, values, fields_index)
    return field if field['conditions'].blank?

    conditions = field['conditions'].map do |condition|
      referenced = fields_index[condition['field_uuid']]
      next condition unless referenced && referenced['areas'].present? &&
                            !state['areas_by_field'].key?(referenced['uuid'])

      condition.slice('operation').merge(
        'action' => 'branch_constant',
        'value' => Submitters::SubmitValues.check_field_condition(condition, values, fields_index)
      )
    end

    field.merge('conditions' => conditions)
  end

  def branch_signer_allowed?(submitter)
    !submitter.declined_at? && !submitter.completed_at? && !submitter.submission.archived_at? &&
      !submitter.submission.completed_at? && !submitter.submission.expired? &&
      !submitter.submission.template&.archived_at? && !submitter.account.archived_at? &&
      Submitters::AuthorizedForForm.call(submitter, current_user, request, with_order: true)
  end

  def maybe_render_not_found_for_search_bot
    return unless DetectBrowserDevice.search_bot?(request.user_agent)

    Rollbar.warning("Search bot: submitter #{@submitter&.id}") if defined?(Rollbar)

    raise ActionController::RoutingError, I18n.t('not_found')
  end

  def maybe_require_link_2fa
    return if Submitters::AuthorizedForForm.pass_link_2fa?(@submitter, current_user, request)

    redirect_to start_form_path(@submitter.submission.template.slug, lang:)
  end

  def maybe_render_locked_page
    return render :archived if @submitter.submission.template&.archived_at? ||
                               @submitter.submission.archived_at? ||
                               @submitter.account.archived_at?
    return render :expired if @submitter.submission.expired?

    render :declined if @submitter.declined_at?
  end

  def maybe_redirect_delegated
    return if @submitter

    submitter_version = SubmitterVersion.find_by!(slug: params[:slug] || params[:submit_form_slug])

    submitter_version.submitter.submission_events.find_by!(event_type: :delegate_form)

    redirect_to submit_form_delegated_path(submitter_version.slug)
  end

  def load_submitter
    @submitter = Submitter.find_by(slug: params[:slug] || params[:submit_form_slug])
  end

  def build_attachments_index(submission)
    ActiveStorage::Attachment.where(record: submission.submitters, name: :attachments)
                             .preload(:blob).index_by(&:uuid)
  end

  def with_order(submitter)
    params[:completed] == 'true' && submitter.present? &&
      submitter.submission.template&.preferences&.dig('submitters_order') == 'preserved'
  end

  def lang
    params[:lang].presence
  end
end
