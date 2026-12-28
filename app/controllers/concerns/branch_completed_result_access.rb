# frozen_string_literal: true

module BranchCompletedResultAccess
  COMPLETED_DOWNLOAD_TTL = 40.minutes

  private

  # Called under the submission lock before and after result generation.
  def authorize_branch_completed_result!(submission, slug:, token:, grant: nil)
    signer = submission.submitters.find_by(slug:)
    raise Branching::InvalidRoute, 'The signer is unavailable' unless signer
    if grant && Submitter.find_signed(grant, purpose: :branch_completed_file)&.id != signer.id
      raise Branching::InvalidRoute, 'The completed file link has expired'
    end

    completed = signer.completed_at? || (signer.viewer? && submission.completed_at?)
    raise Branching::InvalidRoute, 'The signer has not completed' unless completed

    latest = submission.submitters.where.not(completed_at: nil).order(:completed_at, :id).last
    raise Branching::InvalidRoute, 'The result is unavailable' unless latest

    signed = Submitter.find_signed(token, purpose: :download_completed) if token.present? && token != '-'
    signature_valid = signed&.id == signer.id && signed.slug == slug
    staff_access = current_user && current_ability.can?(:read, latest)
    return if signature_valid || staff_access

    signer.association(:submission).target = submission
    unless Submitters::AuthorizedForForm.call(signer, current_user, request, with_order: true) &&
           latest.completed_at >= COMPLETED_DOWNLOAD_TTL.ago
      raise Branching::InvalidRoute, 'The completed download is unavailable'
    end
  end
end
