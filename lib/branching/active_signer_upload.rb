# frozen_string_literal: true

module Branching
  # Serialize attachment publication with branched signing and cleanup.
  module ActiveSignerUpload
    Unavailable = Class.new(StandardError)

    module_function

    def with_signer(submitter, current_user:, request:)
      submission = submitter.submission
      submission.with_lock do
        submitter.lock!
        submitter.association(:submission).target = submission
        allowed = !submission.template_page_branching.nil? &&
                  request.params[:submit_form_slug] == submitter.slug &&
                  !submitter.declined_at? && !submitter.completed_at? && !submitter.viewer? &&
                  !submission.completed_at? && !submission.archived_at? && !submission.expired? &&
                  !submission.template&.archived_at? && !submitter.account.archived_at? &&
                  Submitters::AuthorizedForForm.call(submitter, current_user, request, with_order: true)
        raise Unavailable unless allowed

        yield submitter
      end
    end
  end
end
