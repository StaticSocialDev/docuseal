# frozen_string_literal: true

require_relative 'staff_view'

module Branching
  # Return only published artifacts for the locked, completed request. This
  # method never generates PDFs while holding the submission lock.
  module ArtifactUrls
    module_function

    def call(submission, expires_at:)
      Submission.transaction do
        current = Submission.lock.find(submission.id)
        next { audit: nil, combined: nil } unless current.completed_at? && current.branching_locked_route &&
                                                   !current.template_page_branching.nil?

        state, = StaffView.call(current)
        next { audit: nil, combined: nil } if state['pending_field']

        latest = current.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
        next { audit: nil, combined: nil } unless latest

        audit = published_attachment(current, 'audit_trail', "audit_trail:#{current.id}")
        combined = published_attachment(current, 'combined_document', "combined_document:#{latest.id}")
        { audit: audit && ActiveStorage::Blob.proxy_url(audit.blob, expires_at:),
          combined: combined && ActiveStorage::Blob.proxy_url(combined.blob, expires_at:) }
      end
    end

    def published_attachment(submission, name, key)
      return unless LockEvent.exists?(key:, event_name: :complete)

      attachment = ActiveStorage::Attachment.includes(:blob).find_by(record: submission, name:)
      return unless attachment&.blob&.content_type == 'application/pdf'

      attachment
    end
    private_class_method :published_attachment
  end
end
