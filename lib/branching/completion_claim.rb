# frozen_string_literal: true

require_relative 'worker_session'

module Branching
  # Serialize publication with changes to the completion worker's claim.
  module CompletionClaim
    Lost = Class.new(StandardError)
    Invalid = Class.new(ArgumentError)

    module_function

    def with_lock(work, token)
      raise Invalid, 'A completion work record and token are required' if work.nil? || token.blank?

      unless work.is_a?(BranchCompletionWork) || work.is_a?(BranchArtifactClaim)
        raise Invalid, 'Unsupported publication claim'
      end

      work.class.transaction do
        locked = work.class.lock.find(work.id)
        raise Lost, 'Completion processing claim is no longer valid' unless locked.publication_claim_valid?(token)

        yield
      end
    end

    # Temporary callers publish one artifact and then release the claim, so
    # the completion job remains responsible for downstream notifications.
    def with_temporary(work, key:, timeout:, interval:, on_complete:, on_wait:, finished_error:, timeout_error:,
                       on_finished: nil, &)
      raise Invalid, 'A completion work record is required' unless work

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      loop do
        event = ApplicationRecord.uncached { LockEvent.where(key:).order(:id).last }
        return on_complete.call if event&.event_name == 'complete'
        return on_wait.call if event&.event_name.in?(%w[start retry])

        claimed = false
        result = nil
        attempt = lambda do |backend_pid|
          token = claim_processing(work, backend_pid)
          next unless token

          claimed = true
          result = with_release(work, token, &)
        end
        attempt_with_owner(work, attempt)
        return result if claimed

        work.reload
        if work.is_a?(BranchCompletionWork) && work.finished_at?
          return on_finished.call if on_finished

          raise finished_error, 'Finished completion has no artifact'
        end
        raise timeout_error if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep interval
      end
    end

    def attempt_with_owner(work, attempt)
      if WorkerSession.enabled?
        begin
          WorkerSession.with_owner(work) { |pid| attempt.call(pid) }
        rescue WorkerSession::Busy
          # Another guarded owner is active; wait for its event or claim.
        end
      else
        attempt.call(nil)
      end
    end
    private_class_method :attempt_with_owner

    def claim_processing(work, backend_pid)
      backend_pid ? work.claim_processing!(worker_backend_pid: backend_pid) : work.claim_processing!
    end
    private_class_method :claim_processing

    def with_release(work, token)
      yield(token)
    ensure
      work.release_before_side_effects!(token)
    end
    private_class_method :with_release
  end
end
