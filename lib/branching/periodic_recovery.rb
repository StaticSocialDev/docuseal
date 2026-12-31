# frozen_string_literal: true

require_relative 'recover_unstarted_completions'
require_relative 'recover_interrupted_completions'

module Branching
  # Run explicitly as a separately supervised process with
  # `bin/rails runner 'Branching::PeriodicRecovery.run'`. This scans only
  # unclaimed work. Interrupted claims require a separately enabled experiment;
  # claims that may have sent notifications are never automatically released.
  module PeriodicRecovery
    INTERVAL = 30

    module_function

    def run
      raise 'Branch completion recovery is not enabled' unless ENV['BRANCH_COMPLETION_RECOVERY_ENABLED'] == 'true'

      interrupted = ENV['BRANCH_INTERRUPTED_RECOVERY_ENABLED'] == 'true'
      if interrupted
        raise WorkerSession::Unsupported, 'Experimental worker sessions are disabled' unless WorkerSession.enabled?
        raise WorkerSession::Unsupported, 'Session-pinned PostgreSQL has not been confirmed' unless
          ENV['BRANCH_RECOVERY_SESSION_MODE_CONFIRMED'] == 'true'
      end
      interrupted_cursor = 0
      unstarted_cursor = 0

      loop do
        if interrupted
          begin
            ActiveRecord::Base.connection_pool.with_connection do
              recovered = RecoverInterruptedCompletions.call(after_id: interrupted_cursor)
              interrupted_cursor = recovered[:next_after_id]
              if recovered[:released].positive?
                Rails.logger.info("Interrupted branch recovery: released=#{recovered[:released]}")
              end
            end
          rescue StandardError => e
            # An interrupted-claim scan must not stop the separate scan for
            # work that has never been started.
            Rails.logger.error("Interrupted branch recovery scan failed: #{e.class}")
          end
        end

        begin
          ActiveRecord::Base.connection_pool.with_connection do
            result = RecoverUnstartedCompletions.call(after_id: unstarted_cursor)
            unstarted_cursor = result[:next_after_id]
            Rails.logger.info("Branch completion recovery: queued=#{result[:queued]} failed=#{result[:failed]}") if
              result[:queued].positive? || result[:failed].positive?
          end
        rescue StandardError => e
          # Do not log request contents, recipient details, or credentials.
          Rails.logger.error("Unstarted branch recovery scan failed: #{e.class}")
        end
        sleep INTERVAL
      end
    end
  end
end
