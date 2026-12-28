# frozen_string_literal: true

# A durable record of completion work. A claim is never expired automatically:
# a crashed worker may have sent an external message before it disconnected.
class BranchCompletionWork < ApplicationRecord
  belongs_to :submitter

  def claim_processing!(worker_backend_pid: nil)
    token = SecureRandom.uuid
    now = Time.current
    changed = self.class.where(id:, processing_token: nil, processing_started_at: nil,
                                     side_effects_started_at: nil, finished_at: nil)
                        .update_all(processing_token: token, processing_started_at: now, updated_at: now,
                                    worker_protocol: worker_backend_pid ? 'pg_session_v1' : nil,
                                    worker_backend_pid:)
    token if changed == 1
  end

  def begin_side_effects!(token)
    now = Time.current
    self.class.where(id:, processing_token: token, side_effects_started_at: nil, finished_at: nil)
              .update_all(side_effects_started_at: now, updated_at: now) == 1
  end

  def publication_claim_valid?(token)
    processing_token == token && side_effects_started_at.nil? && finished_at.nil?
  end

  def finish_processing!(token)
    now = Time.current
    self.class.where(id:, processing_token: token, finished_at: nil)
              .where.not(side_effects_started_at: nil)
              .update_all(finished_at: now, updated_at: now) == 1
  end

  # A caught failure before the side-effect boundary may be retried. Never
  # release a different worker's claim or a claim that has crossed it.
  def release_before_side_effects!(token)
    self.class.where(id:, processing_token: token, side_effects_started_at: nil, finished_at: nil)
              .update_all(processing_token: nil, processing_started_at: nil, worker_protocol: nil,
                          worker_backend_pid: nil, updated_at: Time.current) == 1
  end
end
