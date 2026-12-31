# frozen_string_literal: true

require_relative '../../lib/branching/completion_claim'

class ProcessSubmitterCompletionJob
  include Sidekiq::Job

  BCC_LIMIT = 14
  TooManyBcc = Class.new(StandardError)
  MissingCompletionArtifact = Class.new(StandardError)
  CompletionAlreadyClaimed = Class.new(StandardError)
  LostCompletionClaim = Class.new(StandardError)

  def perform(params = {})
    submitter = Submitter.find(params['submitter_id'])
    submission = submitter.submission
    completion_work = if params['branch_completion_work_id']
                        BranchCompletionWork.find_by!(id: params['branch_completion_work_id'],
                                                      submitter_id: submitter.id)
                      end
    if !submission.template_page_branching.nil? && !completion_work
      raise ArgumentError, 'Branched completion requires its work record'
    end
    if completion_work && params['is_last'] != completion_work.is_last
      raise ArgumentError, 'Completion work does not match the signer completion'
    end

    if completion_work&.finished_at?
      ensure_finished_artifacts!(submitter, submission, completion_work)
      return
    end
    if completion_work && Branching::WorkerSession.enabled?
      begin
        return Branching::WorkerSession.with_owner(completion_work) do |backend_pid|
          perform_completion(params, submitter, submission, completion_work, worker_backend_pid: backend_pid)
        end
      rescue Branching::WorkerSession::Busy
        raise CompletionAlreadyClaimed, 'Completion is already being processed'
      end
    end

    perform_completion(params, submitter, submission, completion_work)
  end

  def perform_completion(params, submitter, submission, completion_work, worker_backend_pid: nil)
    processing_token = nil
    if completion_work
      processing_token = if worker_backend_pid
                           completion_work.claim_processing!(worker_backend_pid:)
                         else
                           completion_work.claim_processing!
                         end
      unless processing_token
        completion_work.reload
        if completion_work.finished_at?
          ensure_finished_artifacts!(submitter, submission, completion_work)
          return
        end

        raise CompletionAlreadyClaimed, 'Completion is already being processed or requires review'
      end
    end

    if completion_work
      # A worker that has lost ownership must not write even database-only
      # bookkeeping while a replacement is processing the same completion.
      Branching::CompletionClaim.with_lock(completion_work, processing_token) do
        create_completed_submitter!(submitter)
      end
    else
      create_completed_submitter!(submitter)
    end

    is_last = completion_is_last?(params, submission, submitter)

    generate_completion_artifacts!(submitter, submission, completion_work, processing_token, is_last:)

    begin_completion_notifications!(submitter, completion_work, processing_token)

    run_completion_follow_ups!(params, submitter, submission, completion_work, is_last:)
    if completion_work && !completion_work.finish_processing!(processing_token)
      raise LostCompletionClaim, 'Completion processing claim is no longer valid'
    end
  rescue StandardError
    if completion_work && processing_token
      begin
        completion_work.release_before_side_effects!(processing_token)
      rescue StandardError => e
        Rails.logger.error("Could not release branch completion work #{completion_work.id}: #{e.class}")
      end
    end
    raise
  end

  def completion_is_last?(params, submission, submitter)
    if params.key?('is_last')
      params['is_last']
    else
      viewer_uuids = submission.template_submitters.to_a.filter_map { |s| s['uuid'] if s['is_viewer'] }

      incomplete = submission.submitters.where(completed_at: nil)
      incomplete = incomplete.where.not(uuid: viewer_uuids) if viewer_uuids.present?

      !incomplete.exists? &&
        submitter.completed_at == submission.submitters.maximum(:completed_at)
    end
  end

  def generate_completion_artifacts!(submitter, submission, completion_work, processing_token, is_last:)
    if completion_work && !submission.template_page_branching.nil?
      Submissions::EnsureResultGenerated.call(submitter, completion_work:, processing_token:)
    else
      Submissions::EnsureResultGenerated.call(submitter)
    end

    return unless is_last

    if submission.account.account_configs.exists?(key: AccountConfig::COMBINE_PDF_RESULT_KEY, value: true)
      if completion_work && !submission.template_page_branching.nil?
        Submissions::EnsureCombinedGenerated.call(submitter, completion_work:, processing_token:)
      else
        Submissions::EnsureCombinedGenerated.call(submitter)
      end
    end

    if completion_work && !submission.template_page_branching.nil?
      Submissions::EnsureAuditGenerated.call(submission, completion_work:, processing_token:)
    else
      Submissions::EnsureAuditGenerated.call(submission)
    end
  end

  def begin_completion_notifications!(submitter, completion_work, processing_token)
    return unless completion_work

    # This is a database-only, repeatable bookkeeping step. Finish it before
    # marking notification delivery ambiguous so a caught failure can retry.
    BranchCompletionWork.transaction do
      locked_work = BranchCompletionWork.lock.find(completion_work.id)
      unless locked_work.processing_token == processing_token && locked_work.side_effects_started_at.nil? &&
             locked_work.finished_at.nil?
        raise LostCompletionClaim, 'Completion processing claim is no longer valid'
      end

      create_completed_documents!(submitter)
      unless locked_work.begin_side_effects!(processing_token)
        raise LostCompletionClaim, 'Completion processing claim is no longer valid'
      end
    end
  end

  def run_completion_follow_ups!(params, submitter, submission, completion_work, is_last:)
    follow_up_error = nil
    attempt_follow_up = lambda do |&action|
      action.call
    rescue StandardError => e
      # A branched completion is already committed and has crossed the
      # notification boundary. Attempt independent follow-ups once, but keep
      # the claim for review: the failing enqueue may have been accepted.
      raise unless completion_work

      follow_up_error ||= e
      nil
    end

    attempt_follow_up.call { enqueue_completed_emails(submitter) } if is_last
    create_completed_documents!(submitter) unless completion_work

    send_invitation_email =
      completion_work ? completion_work.send_invitation_email? : params['send_invitation_email'] != false
    if !submission.completed_at && submission.submitters_order_preserved? && send_invitation_email &&
       Submission.exists?(id: submission.id, completed_at: nil)
      next_submitters = attempt_follow_up.call { enqueue_next_submitter_request_notification(submitter) }

      # The viewer calculation depends on the successfully selected next group.
      if !is_last && (next_submitters || !completion_work)
        attempt_follow_up.call { enqueue_next_submitter_viewer_notification(submission, next_submitters) }
      end
    end

    attempt_follow_up.call { enqueue_completed_webhooks(submitter, is_last:) }
    raise follow_up_error if follow_up_error
  end

  def ensure_finished_artifacts!(submitter, submission, completion_work)
    results = submitter.documents_attachments.includes(:blob).to_a
    expected_uuid = "branching-#{submission.id}"
    selected_result = results.one? && results.first.metadata['original_uuid'] == expected_uuid &&
                      results.first.blob.present?
    audit = submission.audit_trail_attachment if completion_work.is_last
    raise MissingCompletionArtifact, 'Finished completion is missing its selected result or audit attachment' unless
      selected_result && (!completion_work.is_last || audit&.blob.present?)

    sha256 = results.first.metadata['sha256']
    unless sha256.is_a?(String) && sha256.present?
      raise MissingCompletionArtifact,
            'Finished completion is missing its result checksum'
    end

    verify_finished_blob!(results.first.blob, expected_sha256: sha256)
    verify_finished_blob!(audit.blob) if completion_work.is_last
  end

  def verify_finished_blob!(blob, expected_sha256: nil)
    digest = Digest::SHA256.new if expected_sha256
    bytes_read = 0
    blob.download do |chunk|
      bytes_read += chunk.bytesize
      digest&.update(chunk)
    end
    valid_size = bytes_read.positive? && bytes_read == blob.byte_size
    valid_digest = digest.nil? || Base64.urlsafe_encode64(digest.digest) == expected_sha256
    return if valid_size && valid_digest

    raise MissingCompletionArtifact, 'Finished completion has an unreadable or inconsistent artifact'
  rescue ActiveStorage::FileNotFoundError
    raise MissingCompletionArtifact, 'Finished completion has a missing stored artifact'
  end

  def create_completed_submitter!(submitter)
    completed_submitter = CompletedSubmitter.find_or_initialize_by(submitter_id: submitter.id)

    return completed_submitter if completed_submitter.persisted?

    submission = submitter.submission

    complete_verification_events, sms_events =
      submitter.submission_events.where(event_type: %i[send_sms send_2fa_sms complete_verification complete_kba])
               .partition { |e| e.event_type == 'complete_verification' || e.event_type == 'complete_kba' }

    complete_verification_event = complete_verification_events.first

    verification_method =
      if complete_verification_event&.event_type == 'complete_kba'
        'kba'
      elsif complete_verification_event
        complete_verification_event.data['method']
      end

    completed_submitter.assign_attributes(
      submission_id: submitter.submission_id,
      account_id: submission.account_id,
      is_first: !CompletedSubmitter.exists?(submission: submitter.submission_id, is_first: true),
      template_id: submission.template_id,
      source: submission.source,
      sms_count: sms_events.sum { |e| e.data['segments'] || 1 },
      verification_method:,
      completed_at: submitter.completed_at
    )

    completed_submitter.save!

    completed_submitter
  rescue ActiveRecord::RecordNotUnique
    retry
  end

  def create_completed_documents!(submitter)
    submitter.documents.filter_map do |attachment|
      next if attachment.metadata['sha256'].blank?

      CompletedDocument.find_or_create_by!(sha256: attachment.metadata['sha256'], submitter_id: submitter.id)
    end
  end

  def enqueue_completed_webhooks(submitter, is_last: false)
    event_uuids = {}

    WebhookUrls.for_account_id(submitter.account_id, %w[form.completed submission.completed]).each do |webhook|
      if webhook.events.include?('form.completed')
        event_uuids['form.completed'] ||= SecureRandom.uuid_v7

        SendFormCompletedWebhookRequestJob.perform_async('submitter_id' => submitter.id,
                                                         'event_uuid' => event_uuids['form.completed'],
                                                         'webhook_url_id' => webhook.id)
      end

      next unless webhook.events.include?('submission.completed') && is_last

      event_uuids['submission.completed'] ||= SecureRandom.uuid_v7

      SendSubmissionCompletedWebhookRequestJob.perform_async('submission_id' => submitter.submission_id,
                                                             'event_uuid' => event_uuids['submission.completed'],
                                                             'webhook_url_id' => webhook.id)
    end
  end

  def enqueue_completed_emails(submitter)
    submission = submitter.submission
    template = submitter.template

    user = submission.created_by_user || template.author

    copy_email_configs = AccountConfigs.find_or_initialize_for_key(submitter.account,
                                                                   AccountConfig::SUBMITTER_DOCUMENTS_COPY_EMAIL_KEY)

    is_copy_email_enabled = documents_copy_email_enabled?(submitter, copy_email_configs)

    if submitter.account.users.exists?(id: user.id) && submission.preferences['send_email'] != false &&
       (!template || template.preferences['completed_notification_email_enabled'] != false)
      user_submitter = submission.submitters.find { |s| s.email == user.email }

      is_sent_to_user =
        if user.role != 'integration' && Users.send_emails?(user) &&
           (!user_submitter || user_submitter.preferences['send_email'] == false || !is_copy_email_enabled) &&
           user.user_configs.find_by(key: UserConfig::RECEIVE_COMPLETED_EMAIL)&.value != false
          SubmitterMailer.completed_email(submitter, user).deliver_later!

          true
        end

      enqueue_bcc_completed_emails(submitter, user, is_sent_to_user)
    end

    enqueue_copy_emails(submitter, copy_email_configs) if is_copy_email_enabled
  end

  def enqueue_bcc_completed_emails(submitter, user, is_sent_to_user)
    bcc_addresses = build_bcc_addresses(submitter.submission).uniq

    raise TooManyBcc, submitter.account_id if Docuseal.multitenant? && bcc_addresses.size > BCC_LIMIT

    bcc_addresses.each do |to|
      next if is_sent_to_user && to == user.email

      SubmitterMailer.completed_email(submitter, user, to:).deliver_later!
    end
  end

  def documents_copy_email_enabled?(submitter, configs)
    return false if submitter.template&.preferences&.dig('documents_copy_email_enabled') == false

    configs.value['enabled'] != false
  end

  def enqueue_copy_emails(submitter, configs)
    to = submitter.submission.submitters.reject { |e| e.preferences['send_email'] == false }
                  .sort_by { |e| e.completed_at || Time.current }.select(&:email?).map(&:friendly_name)

    return if to.blank?

    if configs.value['bcc_recipients'] == true
      to.each { |to| SubmitterMailer.documents_copy_email(submitter, to:).deliver_later! }
    else
      SubmitterMailer.documents_copy_email(submitter, to: to.join(', ')).deliver_later!
    end
  end

  def build_bcc_addresses(submission)
    bcc = submission.preferences['bcc_completed'].presence ||
          submission.template&.preferences&.dig('bcc_completed').presence ||
          submission.account.account_configs
                    .find_by(key: AccountConfig::BCC_EMAILS)&.value

    bcc.to_s.scan(User::EMAIL_REGEXP)
  end

  def enqueue_next_submitter_request_notification(submitter)
    submission = submitter.submission
    submitters_index = submission.submitters.reject(&:viewer?).index_by(&:uuid)

    next_submitter_items =
      if submission.template_submitters.any? { |s| s['order'] }
        submitter_groups =
          submission.template_submitters
                    .group_by.with_index { |s, index| s['order'] || index }
                    .sort_by(&:first).pluck(1)

        current_group_index = submitter_groups.index { |group| group.any? { |s| s['uuid'] == submitter.uuid } }

        if current_group_index && submitter_groups[current_group_index + 1] &&
           submitters_index.values_at(*submitter_groups[current_group_index].pluck('uuid'))
                           .compact.all?(&:completed_at?)
          submitter_groups[current_group_index + 1]
        end
      else
        submission.template_submitters.find do |e|
          sub = submitters_index[e['uuid']]

          next unless sub

          sub.completed_at.blank? && sub.sent_at.blank?
        end
      end

    next_submitters = submitters_index.values_at(*Array.wrap(next_submitter_items).pluck('uuid')).compact

    Submitters.send_signature_requests(next_submitters)

    next_submitters
  end

  def enqueue_next_submitter_viewer_notification(submission, next_submitters)
    viewers = submission.submitters.select(&:viewer?)

    return [] if viewers.blank?

    next_submitter_uuids = next_submitters.to_set(&:uuid)
    viewers_index = viewers.index_by(&:uuid)

    next_viewers =
      if submission.template_submitters.any? { |s| s['order'] }
        next_orders = submission.template_submitters
                                .select { |s| next_submitter_uuids.include?(s['uuid']) }
                                .pluck('order')

        submission.template_submitters.filter_map do |s|
          viewers_index[s['uuid']] if next_orders.include?(s['order'])
        end
      else
        preceding_submitter_uuid = nil

        submission.template_submitters.filter_map do |template_submitter|
          viewer = viewers_index[template_submitter['uuid']]

          if viewer
            viewer if next_submitter_uuids.include?(preceding_submitter_uuid)
          else
            preceding_submitter_uuid = template_submitter['uuid']

            nil
          end
        end
      end

    Submitters.send_signature_requests(next_viewers)
  end
end
