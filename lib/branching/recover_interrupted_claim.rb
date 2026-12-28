# frozen_string_literal: true

require_relative 'worker_session'

module Branching
  # Manual experiment for claims created with WorkerSession. This is not a
  # scheduler and deliberately refuses claims near the notification boundary.
  module RecoverInterruptedClaim
    module_function

    def call(work, older_than:)
      raise WorkerSession::Unsupported, 'Experimental worker sessions are disabled' unless WorkerSession.enabled?

      namespace, id = WorkerSession.lock_key(work)
      work.class.transaction do
        connection = work.class.connection
        unless connection.adapter_name == 'PostgreSQL'
          raise WorkerSession::Unsupported,
                'Worker session requires PostgreSQL'
        end

        current_pid = connection.select_value('SELECT pg_backend_pid()').to_i
        # PostgreSQL advisory locks are reentrant in the same session. Never
        # let a worker interpret its own session lock as an abandoned claim.
        snapshot = work.class.find(work.id)
        if snapshot.worker_backend_pid == current_pid
          :same_session
        elsif connection.select_value("SELECT pg_try_advisory_xact_lock(#{namespace}, #{id})") != true
          :active
        else
          recover_locked(work.class.lock.find(work.id), older_than:, current_pid:)
        end
      end
    end

    def recover_locked(work, older_than:, current_pid:)
      return :same_session if work.worker_backend_pid == current_pid
      return :unsupported unless work.worker_protocol == WorkerSession::PROTOCOL && work.worker_backend_pid.present?
      return :not_claimed if work.processing_token.blank? || work.processing_started_at.nil?
      return :too_recent if work.processing_started_at > older_than
      if work.is_a?(BranchCompletionWork) && (work.side_effects_started_at.present? || work.finished_at.present?)
        return :side_effects_started
      end

      token = work.processing_token
      pending = event_keys(work).filter_map do |key|
        event = LockEvent.where(key:).order(:id).last
        event if event&.event_name.in?(%w[start retry])
      end
      return :conflicting_generation if pending.any? { |event| event.branch_processing_token != token }

      pending.each { |event| LockEvent.create!(key: event.key, event_name: :fail, branch_processing_token: token) }
      raise 'Could not release interrupted branch claim' unless work.release_before_side_effects!(token)

      :released
    end
    private_class_method :recover_locked

    def event_keys(work)
      signer = work.submitter
      if work.is_a?(BranchArtifactClaim)
        ["#{work.kind}:#{signer.id}"]
      else
        keys = ["result_attachments:#{signer.id}"]
        if work.is_last?
          keys.concat(["audit_trail:#{signer.submission_id}", "combined_document:#{signer.id}",
                       "merged_document:#{signer.id}"])
        end
        keys
      end
    end
    private_class_method :event_keys
  end
end
