# frozen_string_literal: true

require_relative 'completion_claim'

module Branching
  # Publish a prepared artifact under its claim. If publication fails, remove
  # only the unattached blob created for this attempt; never mask the failure.
  module PreparedAttachment
    METADATA_KEY = 'branch_preparation_id'

    module_function

    def publish(work, token, key:, no_touch: false)
      preparation_id = SecureRandom.uuid
      attachment = yield(preparation_id)
      CompletionClaim.with_lock(work, token) do
        if no_touch
          ApplicationRecord.no_touching { attachment.save! }
        else
          attachment.save!
        end
        LockEvent.create!(key:, event_name: :complete)
      end
      attachment
    rescue StandardError
      discard_unattached(attachment, preparation_id)
      raise
    end

    def discard_unattached(attachment, preparation_id)
      blob = attachment&.blob
      return unless preparation_id.present? && blob&.persisted?

      marker = blob.metadata[METADATA_KEY] || blob.metadata[METADATA_KEY.to_sym]
      return unless marker == preparation_id
      return if ActiveStorage::Attachment.exists?(blob_id: blob.id)

      # Active Storage also protects attached blobs with a foreign key. A
      # storage outage may still leave an object for later operator cleanup.
      blob.purge
    rescue StandardError => e
      Rails.logger.warn("Could not discard prepared branch artifact: #{e.class}")
    end
  end
end
