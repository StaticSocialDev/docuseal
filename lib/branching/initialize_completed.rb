# frozen_string_literal: true

require_relative 'route_lock'
require_relative 'cleanup_values'

module Branching
  # Called only while a new API-created branch request is still transactional.
  module InitializeCompleted
    module_function

    def call(submission)
      raise InvalidRoute, 'A creation transaction is required' unless Submission.connection.transaction_open?

      signers = submission.submitters.reload.select(&:completed_at?).sort_by { |signer|
        [signer.completed_at, signer.id]
      }
      return if signers.empty?

      signers.each do |signer|
        signer.association(:submission).target = submission
        unless Submitters::AuthorizedForForm.pass_submitters_order?(signer)
          raise InvalidRoute, 'The previous signer must complete first'
        end
      end

      state = RouteLock.state_for(submission)
      raise InvalidRoute, 'Choose the complete document route before signing' if state['pending_field']

      submission.update!(branching_locked_route: RouteLock.lock_data(state))
      is_complete = Submissions.maybe_update_completed_at(submission)
      if is_complete
        CleanupValues.call(submission, state)
        submission.reload
      end

      last = if is_complete
               signers.reject(&:viewer?).last || signers.last
             end
      signers.each do |signer|
        BranchCompletionWork.create!(submitter: signer, is_last: signer == last, send_invitation_email: false)
      end
    end
  end
end
