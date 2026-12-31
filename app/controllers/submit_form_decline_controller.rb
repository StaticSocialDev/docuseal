# frozen_string_literal: true

require_relative '../../lib/branching/route_lock'

class SubmitFormDeclineController < ApplicationController
  skip_before_action :authenticate_user!
  skip_authorization_check

  before_action :load_submitter

  def create
    if @submitter.submission.template_page_branching.nil?
      return redirect_to submit_form_path(@submitter.slug) unless declinable?

      ApplicationRecord.transaction { decline!(@submitter.preferences['default_values'] || {}) }
    else
      return redirect_to submit_form_path(params[:submit_form_slug]) unless decline_branched
    end

    user = @submitter.submission.created_by_user || @submitter.template.author

    if Users.send_emails?(user) &&
       user.user_configs.find_by(key: UserConfig::RECEIVE_DECLINED_EMAIL)&.value != false
      SubmitterMailer.declined_email(@submitter, user).deliver_later!
    end

    WebhookUrls.enqueue_events(@submitter, 'form.declined')

    redirect_to submit_form_path(@submitter.slug)
  end

  private

  def declinable?
    !declining_disabled? && !@submitter.declined_at? && !@submitter.completed_at? &&
      !@submitter.submission.archived_at? && !@submitter.submission.expired? &&
      !@submitter.submission.template&.archived_at? && !@submitter.viewer? &&
      Submitters::AuthorizedForForm.call(@submitter, current_user, request, with_order: true)
  end

  def decline!(values)
    @submitter.update!(declined_at: Time.current, values: values)
    SubmissionEvents.create_with_tracking_data(@submitter, 'decline_form', request, { reason: params[:reason] })
  end

  def decline_branched
    @submitter = Branching::RouteLock.with_submitter(@submitter.id) do |signer, submission|
      @submitter = signer
      unless signer.slug == params[:submit_form_slug] && declinable?
        raise Branching::InvalidRoute,
              'Signer cannot decline'
      end

      values = (signer.preferences['default_values'] || {}).deep_dup
      if submission.branching_locked_route
        anchor_ids = submission.template_page_branching.fetch('nodes').values.filter_map do |node|
          node['field_uuid'] if node['type'] == 'choice'
        end
        submission.template_fields.each do |field|
          next unless field['submitter_uuid'] == signer.uuid && anchor_ids.include?(field['uuid'])

          id = field['uuid']
          signer.values.key?(id) ? values[id] = signer.values[id] : values.delete(id)
        end
      end
      decline!(values)
      signer
    end
    true
  rescue Branching::InvalidRoute
    false
  end

  def declining_disabled?
    @submitter.account.account_configs.find_by(key: AccountConfig::ALLOW_TO_DECLINE_KEY)&.value == false
  end

  def load_submitter
    @submitter = Submitter.find_by!(slug: params[:submit_form_slug])
  end
end
