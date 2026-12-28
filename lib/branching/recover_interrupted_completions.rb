# frozen_string_literal: true

require_relative 'recover_interrupted_claim'

module Branching
  # Experimental sweep for completion claims only. The caller must have
  # verified session-pinned PostgreSQL and a coordinated worker rollout.
  module RecoverInterruptedCompletions
    MINIMUM_AGE = 2.minutes
    BATCH_SIZE = 100

    module_function

    def call(now: Time.current, after_id: 0)
      raise WorkerSession::Unsupported, 'Experimental worker sessions are disabled' unless WorkerSession.enabled?
      raise WorkerSession::Unsupported, 'Session-pinned PostgreSQL has not been confirmed' unless
        ENV['BRANCH_RECOVERY_SESSION_MODE_CONFIRMED'] == 'true'
      raise WorkerSession::Unsupported, 'Worker sessions require PostgreSQL' unless
        ActiveRecord::Base.connection.adapter_name == 'PostgreSQL'
      raise ArgumentError,
            'Recovery cursor must be a nonnegative integer' unless after_id.is_a?(Integer) && after_id >= 0

      cutoff = now - MINIMUM_AGE
      candidates = BranchCompletionWork.where(worker_protocol: WorkerSession::PROTOCOL,
                                              side_effects_started_at: nil, finished_at: nil)
                                       .where.not(processing_token: nil)
                                       .where.not(worker_backend_pid: nil)
                                       .where('processing_started_at <= ?', cutoff)
                                       .where('id > ?', after_id)
                                       .order(:id).limit(BATCH_SIZE).to_a
      counts = Hash.new(0)
      candidates.each do |work|
        begin
          counts[RecoverInterruptedClaim.call(work, older_than: cutoff)] += 1
        rescue StandardError => e
          counts[:failed] += 1
          Rails.logger.error("Interrupted branch recovery failed: #{e.class}")
        end
      end
      # Move past active or otherwise ineligible claims so a full batch cannot
      # indefinitely hide newer claims. Wrap after the final partial batch.
      counts[:next_after_id] = candidates.size == BATCH_SIZE ? candidates.last.id : 0
      counts
    end
  end
end
