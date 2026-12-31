# frozen_string_literal: true

require_relative '../branching/completion_claim'
require_relative '../branching/prepared_attachment'

module Submissions
  module EnsureAuditGenerated
    WAIT_FOR_RETRY = 2.seconds
    CHECK_EVENT_INTERVAL = 1.second
    CHECK_COMPLETE_TIMEOUT = 90.seconds
    KEY_PREFIX = 'audit_trail'

    WaitForCompleteTimeout = Class.new(StandardError)
    NotCompletedYet = Class.new(StandardError)
    GenerationFailed = Class.new(StandardError)
    LostCompletionClaim = Branching::CompletionClaim::Lost
    InvalidCompletionClaim = Branching::CompletionClaim::Invalid

    module_function

    def call(submission, completion_work: nil, processing_token: nil)
      return nil unless submission

      raise NotCompletedYet unless submission.completed_at?
      if !submission.template_page_branching.nil? && completion_work.nil?
        return generate_with_temporary_claim(submission)
      end

      generate(submission, completion_work:, processing_token:)
    end

    def generate_with_temporary_claim(submission)
      last_submitter = submission.submitters.where.not(completed_at: nil).order(completed_at: :desc, id: :desc).first
      raise NotCompletedYet unless last_submitter

      # Audit rendering also reads the last result. Generate it before taking
      # the same signer's claim to avoid waiting on our own claim.
      Submissions::EnsureResultGenerated.call(last_submitter)
      work = BranchCompletionWork.find_by(submitter_id: last_submitter.id, is_last: true)
      raise InvalidCompletionClaim, 'Branched submission has no final completion work' unless work

      key = [KEY_PREFIX, submission.id].join(':')
      Branching::CompletionClaim.with_temporary(
        work, key:, timeout: CHECK_COMPLETE_TIMEOUT, interval: CHECK_EVENT_INTERVAL,
              on_complete: -> { ActiveStorage::Attachment.find_by(record: submission, name: 'audit_trail') },
              on_wait: -> { wait_for_complete_or_fail(submission) },
              finished_error: GenerationFailed, timeout_error: WaitForCompleteTimeout
      ) do |token|
        generate(submission, completion_work: work, processing_token: token)
      end
    end
    private_class_method :generate_with_temporary_claim

    def generate(submission, completion_work:, processing_token:)
      if completion_work && (submission.template_page_branching.nil? ||
                             completion_work.submitter.submission_id != submission.id || processing_token.blank?)
        raise InvalidCompletionClaim, 'Completion claim does not match the branched submission'
      end

      total_wait_time ||= 0
      key = [KEY_PREFIX, submission.id].join(':')

      if ApplicationRecord.uncached { LockEvent.exists?(key:, event_name: :complete) }
        return submission.audit_trail_attachment
      end

      waiting_for_generator = false
      events = ApplicationRecord.uncached { LockEvent.where(key:).order(:id).to_a }

      if events.present? && events.last.event_name.in?(%w[start retry])
        waiting_for_generator = true
        wait_for_complete_or_fail(submission)
      else
        event_name = events.present? ? :retry : :start
        publish_generated(submission, key, event_name, completion_work, processing_token)
      end
    rescue ActiveRecord::RecordNotUnique
      sleep WAIT_FOR_RETRY

      total_wait_time += WAIT_FOR_RETRY

      total_wait_time > CHECK_COMPLETE_TIMEOUT ? raise : retry
    rescue StandardError => e
      Rollbar.error(e) if defined?(Rollbar)
      Rails.logger.error(e)

      record_generation_failure(submission, key, completion_work, processing_token, e, waiting_for_generator)

      raise
    end
    private_class_method :generate

    def publish_generated(submission, key, event_name, completion_work, processing_token)
      if completion_work
        Branching::CompletionClaim.with_lock(completion_work, processing_token) do
          LockEvent.create!(key:, event_name:, branch_processing_token: processing_token)
        end
        result = Branching::PreparedAttachment.publish(completion_work, processing_token, key:) do |preparation_id|
          Submissions::GenerateAuditTrail.call(submission, defer_attachment: true, preparation_id:)
        end
      else
        LockEvent.create!(key:, event_name:)

        result = Submissions::GenerateAuditTrail.call(submission)

        LockEvent.create!(key:, event_name: :complete)
      end
      result
    end
    private_class_method :publish_generated

    def record_generation_failure(submission, key, completion_work, processing_token, error, waiting_for_generator)
      waiting_failure = waiting_for_generator && error.is_a?(GenerationFailed)
      waiting_timeout = waiting_for_generator && error.is_a?(WaitForCompleteTimeout) &&
                        !submission.template_page_branching.nil?
      return if waiting_failure || waiting_timeout || error.is_a?(LostCompletionClaim) ||
                error.is_a?(InvalidCompletionClaim)

      if completion_work
        begin
          Branching::CompletionClaim.with_lock(completion_work, processing_token) { LockEvent.create!(key:, event_name: :fail) }
        rescue LostCompletionClaim
          # A stale worker must not mark a replacement worker's audit failed.
        end
      else
        LockEvent.create!(key:, event_name: :fail)
      end
    end
    private_class_method :record_generation_failure

    def wait_for_complete_or_fail(submission)
      total_wait_time = 0

      loop do
        sleep CHECK_EVENT_INTERVAL
        total_wait_time += CHECK_EVENT_INTERVAL

        last_event =
          ApplicationRecord.uncached do
            LockEvent.where(key: [KEY_PREFIX, submission.id].join(':')).order(:id).last
          end

        raise GenerationFailed, 'Audit generation failed in another worker' if last_event.event_name == 'fail'
        if last_event.event_name == 'complete'
          break ApplicationRecord.uncached do
            ActiveStorage::Attachment.find_by(record: submission, name: 'audit_trail')
          end
        end

        raise WaitForCompleteTimeout if total_wait_time > CHECK_COMPLETE_TIMEOUT
      end
    end
  end
end
