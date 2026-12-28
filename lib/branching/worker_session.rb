# frozen_string_literal: true

module Branching
  # Experimental. Enable only with a direct/session-pinned PostgreSQL
  # connection and no older worker versions. Transaction poolers are unsafe.
  module WorkerSession
    Busy = Class.new(StandardError)
    Unsupported = Class.new(StandardError)
    COMPLETION_NAMESPACE = 786_473_101
    ARTIFACT_NAMESPACE = 786_473_102
    MAX_ID = (2**31) - 1
    PROTOCOL = 'pg_session_v1'

    module_function

    def enabled?
      ENV['BRANCH_EXPERIMENTAL_WORKER_SESSION'] == '1'
    end

    def lock_key(work)
      namespace = case work
                  when BranchCompletionWork then COMPLETION_NAMESPACE
                  when BranchArtifactClaim then ARTIFACT_NAMESPACE
                  else raise Unsupported, 'Unsupported branch claim'
                  end
      id = work.id
      unless id.is_a?(Integer) && id.positive? && id <= MAX_ID
        raise Unsupported,
              'Branch claim ID is outside the supported lock range'
      end

      [namespace, id]
    end

    # The connection is held by this thread until the block returns. If it
    # disconnects, database-row claim fencing still protects publication.
    def with_owner(work)
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        raise Unsupported, 'Worker session requires PostgreSQL' unless connection.adapter_name == 'PostgreSQL'

        namespace, id = lock_key(work)
        acquired = connection.select_value("SELECT pg_try_advisory_lock(#{namespace}, #{id})")
        raise Busy, 'Branch work is owned by another session' unless acquired == true

        begin
          yield connection.select_value('SELECT pg_backend_pid()').to_i
        ensure
          connection.select_value("SELECT pg_advisory_unlock(#{namespace}, #{id})")
        end
      end
    end
  end
end
