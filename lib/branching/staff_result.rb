# frozen_string_literal: true

require_relative 'staff_view'
require_relative 'result_pdf'

module Branching
  # The callback runs under the submission lock, after generation and a fresh
  # route/recipient check. PDF generation itself must run outside that lock.
  module StaffResult
    module_function

    def call(submission, combined:, authorize:)
      attempts = submission.submitters.count + 1
      attempts.times do
        signer = submission.with_lock do
          authorize.call(submission)
          check_route!(submission, combined:)
          submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
        end
        raise InvalidRoute, 'No signer has completed' unless signer

        attachment = selected_attachment(submission, signer, combined:)
        validate_pdf!(attachment)

        completed = submission.with_lock do
          authorize.call(submission)
          check_route!(submission, combined:)
          latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
          next false if latest&.id != signer.id

          unless ActiveStorage::Attachment.exists?(id: attachment.id)
            raise InvalidRoute,
                  'The selected result is unavailable'
          end

          signer.association(:submission).target = submission
          format = AccountConfig.find_or_initialize_by(account_id: signer.account_id,
                                                       key: AccountConfig::DOCUMENT_FILENAME_FORMAT_KEY).value
          filename = Submitters.build_document_filename(signer, attachment.blob, format)
          yield attachment, filename
          true
        end
        return if completed
      end
      raise InvalidRoute, 'The request changed while the result was prepared'
    end

    def validate_pdf!(attachment)
      return if attachment && attachment.blob.content_type == 'application/pdf'

      raise InvalidRoute, 'The selected result is unavailable'
    end
    private_class_method :validate_pdf!

    def selected_attachment(submission, signer, combined:)
      return Submissions::EnsureCombinedGenerated.call(signer) if combined

      results = Submissions::EnsureResultGenerated.call(signer).to_a
      results.first if results.one? && results.first.metadata['original_uuid'] == ResultPdf.output_uuid(submission)
    end
    private_class_method :selected_attachment

    def check_route!(submission, combined:)
      raise InvalidRoute, 'Branching is not configured' if submission.template_page_branching.nil?

      state, = StaffView.call(submission)
      if submission.branching_locked_route.nil? || state['pending_field'] || (combined && !submission.completed_at?)
        raise InvalidRoute, 'The selected result is not available'
      end
    end
    private_class_method :check_route!
  end
end
