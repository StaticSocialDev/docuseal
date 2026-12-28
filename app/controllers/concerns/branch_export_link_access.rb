# frozen_string_literal: true

module BranchExportLinkAccess
  private

  # Match the existing blob proxy's account settings and link lifetime.
  def authorize_branch_export_link!(submitter, expires_at)
    return if current_user && current_ability.can?(:read, submitter)

    configs = submitter.account.account_configs.where(key: [AccountConfig::DOWNLOAD_LINKS_AUTH_KEY,
                                                            AccountConfig::DOWNLOAD_LINKS_EXPIRE_KEY])
    if configs.any? { |config| config.key == AccountConfig::DOWNLOAD_LINKS_AUTH_KEY && config.value }
      raise CanCan::AccessDenied
    end
    return if expires_at && expires_at >= Time.current.to_i
    if expires_at.nil? && configs.any? { |config| config.key == AccountConfig::DOWNLOAD_LINKS_EXPIRE_KEY && config.value == false }
      return
    end

    raise CanCan::AccessDenied
  end
end
