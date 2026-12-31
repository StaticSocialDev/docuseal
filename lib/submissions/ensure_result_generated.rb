# frozen_string_literal: true

require_relative '../branching/completion_claim'
require_relative '../branching/prepared_attachment'

module Submissions
  module EnsureResultGenerated
    WAIT_FOR_RETRY = 2.seconds
    CHECK_EVENT_INTERVAL = 1.second
    CHECK_COMPLETE_TIMEOUT = 90.seconds

    WaitForCompleteTimeout = Class.new(StandardError)
    NotCompletedYet = Class.new(StandardError)
    GenerationFailed = Class.new(StandardError)
    LostCompletionClaim = Branching::CompletionClaim::Lost
    InvalidCompletionClaim = Branching::CompletionClaim::Invalid

    module_function

    def call(submitter, completion_work: nil, processing_token: nil)
      return [] unless submitter

      raise NotCompletedYet unless submitter.completed_at?
      if !submitter.submission.template_page_branching.nil? && completion_work.nil?
        return generate_with_temporary_claim(submitter)
      end

      generate(submitter, completion_work:, processing_token:)
    end

    # An on-demand or nested caller may prepare a result, but it must own the
    # same work claim as the completion job before it can publish anything.
    def generate_with_temporary_claim(submitter)
      work = BranchCompletionWork.find_by(submitter_id: submitter.id)
      raise InvalidCompletionClaim, 'Branched signer has no completion work' unless work

      key = ['result_attachments', submitter.id].join(':')
      Branching::CompletionClaim.with_temporary(
        work, key:, timeout: CHECK_COMPLETE_TIMEOUT, interval: CHECK_EVENT_INTERVAL,
              on_complete: -> { submitter.documents.reload }, on_wait: -> { wait_for_complete_or_fail(submitter) },
              finished_error: GenerationFailed, timeout_error: WaitForCompleteTimeout
      ) do |token|
        generate(submitter, completion_work: work, processing_token: token)
      end
    end
    private_class_method :generate_with_temporary_claim

    def generate(submitter, completion_work:, processing_token:)
      if completion_work && (submitter.submission.template_page_branching.nil? ||
                             completion_work.submitter_id != submitter.id || processing_token.blank?)
        raise InvalidCompletionClaim, 'Completion claim does not match the branched signer'
      end

      total_wait_time ||= 0
      key = ['result_attachments', submitter.id].join(':')

      return submitter.documents.reload if ApplicationRecord.uncached { LockEvent.exists?(key:, event_name: :complete) }

      waiting_for_generator = false
      events = ApplicationRecord.uncached { LockEvent.where(key:).order(:id).to_a }

      if events.present? && events.last.event_name.in?(%w[start retry])
        waiting_for_generator = true
        wait_for_complete_or_fail(submitter)
      else
        event_name = events.present? ? :retry : :start
        documents = publish_generated(submitter, key, event_name, completion_work, processing_token)

        submitter.documents.reset

        documents
      end
    rescue ActiveRecord::RecordNotUnique
      sleep WAIT_FOR_RETRY
      total_wait_time += WAIT_FOR_RETRY

      total_wait_time > CHECK_COMPLETE_TIMEOUT ? raise : retry
    rescue StandardError => e
      Rollbar.error(e) if defined?(Rollbar)
      Rails.logger.error(e)

      # Only the worker waiting on this same result may leave its event alone.
      # An owner can encounter these errors while generating a different PDF.
      record_generation_failure(submitter, key, completion_work, processing_token, e, waiting_for_generator)

      raise
    end
    private_class_method :generate

    def publish_generated(submitter, key, event_name, completion_work, processing_token)
      if completion_work
        Branching::CompletionClaim.with_lock(completion_work, processing_token) do
          LockEvent.create!(key:, event_name:, branch_processing_token: processing_token)
        end
        attachment = Branching::PreparedAttachment.publish(
          completion_work, processing_token, key:, no_touch: true
        ) do |preparation_id|
          GenerateResultAttachments.prepare_branch_result(submitter, preparation_id:)
        end
        documents = [attachment]
      else
        LockEvent.create!(key:, event_name:)

        documents = GenerateResultAttachments.call(submitter)

        LockEvent.create!(key:, event_name: :complete)
      end
      documents
    end
    private_class_method :publish_generated

    def record_generation_failure(submitter, key, completion_work, processing_token, error, waiting_for_generator)
      waiting_failure = waiting_for_generator && error.is_a?(GenerationFailed)
      waiting_timeout = waiting_for_generator && error.is_a?(WaitForCompleteTimeout) &&
                        !submitter.submission.template_page_branching.nil?
      return if waiting_failure || waiting_timeout || error.is_a?(LostCompletionClaim) ||
                error.is_a?(InvalidCompletionClaim)

      if completion_work
        begin
          Branching::CompletionClaim.with_lock(completion_work, processing_token) { LockEvent.create!(key:, event_name: :fail) }
        rescue LostCompletionClaim
          # A stale worker must not mark a replacement worker's result failed.
        end
      else
        LockEvent.create!(key:, event_name: :fail)
      end
    end
    private_class_method :record_generation_failure

    def wait_for_complete_or_fail(submitter)
      total_wait_time = 0

      loop do
        sleep CHECK_EVENT_INTERVAL
        total_wait_time += CHECK_EVENT_INTERVAL

        last_event =
          ApplicationRecord.uncached do
            LockEvent.where(key: ['result_attachments', submitter.id].join(':')).order(:id).last
          end

        raise GenerationFailed, 'Result generation failed in another worker' if last_event.event_name == 'fail'
        break submitter.documents.reload if last_event.event_name == 'complete'

        raise WaitForCompleteTimeout if total_wait_time > CHECK_COMPLETE_TIMEOUT
      end
    end
  end
end
