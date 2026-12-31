# frozen_string_literal: true

require_relative '../branching/completion_claim'
require_relative '../branching/prepared_attachment'

module Submissions
  module EnsureCombinedGenerated
    WAIT_FOR_RETRY = 2.seconds
    CHECK_EVENT_INTERVAL = 1.second
    CHECK_COMPLETE_TIMEOUT = 90.seconds
    KEY_PREFIX = 'combined_document'

    WaitForCompleteTimeout = Class.new(StandardError)
    NotCompletedYet = Class.new(StandardError)
    GenerationFailed = Class.new(StandardError)
    LostCompletionClaim = Branching::CompletionClaim::Lost
    InvalidCompletionClaim = Branching::CompletionClaim::Invalid

    module_function

    def call(submitter, with_audit: true, completion_work: nil, processing_token: nil)
      return nil unless submitter

      raise NotCompletedYet if !submitter.completed_at? ||
                               !submitter.submission.completed_at?
      if !submitter.submission.template_page_branching.nil? && completion_work.nil?
        return generate_with_temporary_claim(submitter, with_audit:)
      end

      generate(submitter, with_audit:, claim: completion_work, processing_token:)
    end

    def generate_with_temporary_claim(submitter, with_audit:)
      # Combined rendering reads the last signed result, including when it
      # builds an audit. Prepare that dependency before taking the same claim.
      Submissions::EnsureResultGenerated.call(submitter)
      work = BranchCompletionWork.find_by(submitter_id: submitter.id, is_last: true)
      raise InvalidCompletionClaim, 'Branched signer has no final completion work' unless work

      key = [artifact_name(with_audit), submitter.id].join(':')
      temporary = lambda do |claim|
        Branching::CompletionClaim.with_temporary(
          claim, key:, timeout: CHECK_COMPLETE_TIMEOUT, interval: CHECK_EVENT_INTERVAL,
                 on_complete: -> { find_attachment(submitter, with_audit:) },
                 on_wait: lambda {
                   if with_audit
                     wait_for_complete_or_fail(submitter)
                   else
                     wait_for_complete_or_fail(submitter, with_audit: false)
                   end
                 },
                 finished_error: GenerationFailed, timeout_error: WaitForCompleteTimeout,
                 on_finished: lambda {
                   artifact_claim = BranchArtifactClaim.create_or_find_by!(submitter_id: submitter.id,
                                                                           kind: artifact_name(with_audit))
                   temporary.call(artifact_claim)
                 }
        ) do |token|
          generate(submitter, with_audit:, claim:, processing_token: token)
        end
      end
      temporary.call(work)
    end
    private_class_method :generate_with_temporary_claim

    def generate(submitter, with_audit:, claim:, processing_token:)
      validate_claim!(submitter, claim, processing_token, with_audit:)

      total_wait_time ||= 0
      key = [artifact_name(with_audit), submitter.id].join(':')

      if ApplicationRecord.uncached { LockEvent.exists?(key:, event_name: :complete) }
        return find_attachment(submitter, with_audit:)
      end

      waiting_for_generator = false
      events = ApplicationRecord.uncached { LockEvent.where(key:).order(:id).to_a }

      if events.present? && events.last.event_name.in?(%w[start retry])
        waiting_for_generator = true
        with_audit ? wait_for_complete_or_fail(submitter) : wait_for_complete_or_fail(submitter, with_audit: false)
      else
        event_name = events.present? ? :retry : :start
        publish_combined(submitter, key, event_name, with_audit:, claim:, processing_token:)
      end
    rescue ActiveRecord::RecordNotUnique
      sleep WAIT_FOR_RETRY
      total_wait_time += WAIT_FOR_RETRY

      total_wait_time > CHECK_COMPLETE_TIMEOUT ? raise : retry
    rescue StandardError => e
      Rollbar.error(e) if defined?(Rollbar)
      Rails.logger.error(e)

      record_generation_failure(submitter, key, claim, processing_token, e, waiting_for_generator)

      raise
    end
    private_class_method :generate

    def validate_claim!(submitter, claim, processing_token, with_audit:)
      return unless claim
      return unless submitter.submission.template_page_branching.nil? || claim.submitter_id != submitter.id ||
                    processing_token.blank? ||
                    (claim.is_a?(BranchArtifactClaim) && claim.kind != artifact_name(with_audit))

      raise InvalidCompletionClaim, 'Completion claim does not match the branched signer'
    end
    private_class_method :validate_claim!

    def publish_combined(submitter, key, event_name, with_audit:, claim:, processing_token:)
      if claim
        Branching::CompletionClaim.with_lock(claim, processing_token) do
          LockEvent.create!(key:, event_name:, branch_processing_token: processing_token)
        end
        result = Branching::PreparedAttachment.publish(claim, processing_token, key:) do |preparation_id|
          Submissions::GenerateCombinedAttachment.call(submitter, with_audit:, defer_attachment: true,
                                                                  preparation_id:)
        end
      else
        LockEvent.create!(key:, event_name:)

        result = if with_audit
                   Submissions::GenerateCombinedAttachment.call(submitter)
                 else
                   Submissions::GenerateCombinedAttachment.call(submitter, with_audit: false)
                 end

        LockEvent.create!(key:, event_name: :complete)
      end
      result
    end
    private_class_method :publish_combined

    def record_generation_failure(submitter, key, claim, processing_token, error, waiting_for_generator)
      waiting_failure = waiting_for_generator && error.is_a?(GenerationFailed)
      waiting_timeout = waiting_for_generator && error.is_a?(WaitForCompleteTimeout) &&
                        !submitter.submission.template_page_branching.nil?
      return if waiting_failure || waiting_timeout || error.is_a?(LostCompletionClaim) ||
                error.is_a?(InvalidCompletionClaim)

      if claim
        begin
          Branching::CompletionClaim.with_lock(claim, processing_token) { LockEvent.create!(key:, event_name: :fail) }
        rescue LostCompletionClaim
          # A stale worker must not mark a replacement worker's file failed.
        end
      else
        LockEvent.create!(key:, event_name: :fail)
      end
    end
    private_class_method :record_generation_failure

    def wait_for_complete_or_fail(submitter, with_audit: true)
      total_wait_time = 0

      loop do
        sleep CHECK_EVENT_INTERVAL
        total_wait_time += CHECK_EVENT_INTERVAL

        last_event =
          ApplicationRecord.uncached do
            LockEvent.where(key: [artifact_name(with_audit), submitter.id].join(':')).order(:id).last
          end

        if last_event.event_name == 'fail'
          raise GenerationFailed,
                'Combined document generation failed in another worker'
        end
        if last_event.event_name == 'complete'
          break ApplicationRecord.uncached do
            find_attachment(submitter, with_audit:)
          end
        end

        raise WaitForCompleteTimeout if total_wait_time > CHECK_COMPLETE_TIMEOUT
      end
    end

    def artifact_name(with_audit)
      with_audit ? KEY_PREFIX : 'merged_document'
    end
    private_class_method :artifact_name

    def find_attachment(submitter, with_audit:)
      ActiveStorage::Attachment.find_by(record: submitter.submission, name: artifact_name(with_audit))
    end
    private_class_method :find_attachment
  end
end
