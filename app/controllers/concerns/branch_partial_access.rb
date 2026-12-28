# frozen_string_literal: true

module BranchPartialAccess
  private

  # Called while the submission is locked; the grant is required for a file URL.
  def authorize_branch_partial!(submission, signer, grant: nil)
    if grant && Submitter.find_signed(grant, purpose: :branch_partial_file)&.id != signer.id
      raise Branching::InvalidRoute, 'The partial file link has expired'
    end

    signer.association(:submission).target = submission
    allowed = !signer.declined_at? && !signer.completed_at? && !submission.archived_at? &&
              !submission.expired? && !submission.completed_at? && !submission.template&.archived_at? &&
              !signer.account.archived_at? &&
              !AccountConfig.exists?(account_id: signer.account_id, key: AccountConfig::ALLOW_TO_PARTIAL_DOWNLOAD_KEY,
                                     value: false) &&
              Submitters::AuthorizedForForm.call(signer, current_user, request, with_order: true)
    raise Branching::InvalidRoute, 'The partial download is unavailable' unless allowed
  end
end
