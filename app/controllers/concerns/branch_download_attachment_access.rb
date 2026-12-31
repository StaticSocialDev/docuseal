# frozen_string_literal: true

module BranchDownloadAttachmentAccess
  private

  # Match the existing blob proxy's account-level download authentication.
  def authorize_branch_attachment!(attachment)
    config = AccountConfig.find_by(account_id: attachment.record.account_id,
                                   key: AccountConfig::DOWNLOAD_LINKS_AUTH_KEY)
    require_auth = config&.value
    return unless require_auth
    return if current_user && current_ability.can?(:read, attachment.record)

    raise CanCan::AccessDenied
  end
end
