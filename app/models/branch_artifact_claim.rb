# frozen_string_literal: true

# Ownership for an optional artifact requested after signing has finished.
# Claims do not expire automatically: safe stale-owner recovery is not ready.
class BranchArtifactClaim < ApplicationRecord
  KINDS = %w[combined_document merged_document].freeze

  belongs_to :submitter
  validates :kind, inclusion: { in: KINDS }

  def claim_processing!(worker_backend_pid: nil)
    token = SecureRandom.uuid
    now = Time.current
    changed = self.class.where(id:, processing_token: nil, processing_started_at: nil)
                        .update_all(processing_token: token, processing_started_at: now, updated_at: now,
                                    worker_protocol: worker_backend_pid ? 'pg_session_v1' : nil,
                                    worker_backend_pid:)
    token if changed == 1
  end

  def release_before_side_effects!(token)
    self.class.where(id:, processing_token: token)
              .update_all(processing_token: nil, processing_started_at: nil, worker_protocol: nil,
                          worker_backend_pid: nil, updated_at: Time.current) == 1
  end

  def publication_claim_valid?(token)
    processing_token == token
  end
end
