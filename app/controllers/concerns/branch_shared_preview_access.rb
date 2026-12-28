# frozen_string_literal: true

module BranchSharedPreviewAccess
  SHARED_PREVIEW_TTL = 40.minutes

  private

  # Call while the submission is locked, including when serving a page image.
  def authorize_branch_shared_preview!(submission, token: nil)
    raise Branching::InvalidRoute, 'The account is unavailable' if submission.account.archived_at?

    signed = Submitter.find_signed(token, purpose: :download_completed) if token.present?
    return if signed && signed.submission_id == submission.id
    return if current_user && current_ability.can?(:read, submission)

    latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
    protected_recipient = submission.submitters.any? do |signer|
      signer.preferences['require_phone_2fa'] || signer.preferences['require_email_2fa']
    end
    protected_template = submission.template&.preferences&.dig('require_phone_2fa') ||
                         submission.template&.preferences&.dig('require_email_2fa')
    unless submission.completed_at? && latest && latest.completed_at > SHARED_PREVIEW_TTL.ago &&
           !protected_recipient && !protected_template
      raise Branching::InvalidRoute, 'The shared preview is unavailable'
    end
  end

  # Shared downloads do not use the email signature token; signed recipients
  # use the existing completed-signer download route instead.
  def authorize_branch_shared_download!(submission, grant: nil)
    raise Branching::InvalidRoute, 'The account is unavailable' if submission.account.archived_at?
    if grant && Submission.find_signed(grant, purpose: :branch_shared_file)&.id != submission.id
      raise Branching::InvalidRoute, 'The shared download link has expired'
    end
    return if current_user && current_ability.can?(:read, submission)

    latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
    protected_recipient = submission.submitters.any? do |signer|
      signer.preferences['require_phone_2fa'] || signer.preferences['require_email_2fa']
    end
    protected_template = submission.template&.preferences&.dig('require_phone_2fa') ||
                         submission.template&.preferences&.dig('require_email_2fa')
    unless latest && latest.completed_at >= SHARED_PREVIEW_TTL.ago && !protected_recipient && !protected_template
      raise Branching::InvalidRoute, 'The shared download is unavailable'
    end
  end
end
