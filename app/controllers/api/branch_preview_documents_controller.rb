# frozen_string_literal: true

require_relative '../../../lib/branching/preview_pdf'
require_relative '../../../lib/branching/staff_result'

module Api
  class BranchPreviewDocumentsController < ApiBaseController
    skip_before_action :authenticate_user!
    skip_authorization_check

    before_action :set_cors_headers
    before_action :set_noindex_headers
    before_action :set_security_headers

    def show
      response.headers['Cache-Control'] = 'private, no-store'
      id, purpose, expiry = ApplicationRecord.signed_id_verifier.verified(params[:signed_uuid])
      raise Branching::InvalidRoute, 'Invalid preview link' unless id.is_a?(Integer) && purpose == 'branch_preview' &&
                                                                   (expiry.nil? || expiry.is_a?(Integer))
      raise Branching::InvalidRoute, 'Preview is unavailable' if DetectBrowserDevice.search_bot?(request.user_agent)

      submission = Submission.find(id)
      authorize_link = ->(current) { authorize_preview_link!(current, expiry) }
      if submission.completed_at?
        send_completed_result(submission, authorize_link)
      else
        begin
          Branching::PreviewPdf.call(submission, authorize: authorize_link) do |bytes|
            send_data bytes, type: 'application/pdf', disposition: disposition, filename: params[:filename]
          end
        rescue Branching::InvalidRoute
          raise unless submission.reload.completed_at?

          send_completed_result(submission, authorize_link)
        end
      end
    rescue Branching::InvalidRoute, ActiveRecord::RecordNotFound
      head :not_found
    end

    private

    def send_completed_result(submission, authorize_link)
      Branching::StaffResult.call(submission, combined: false, authorize: authorize_link) do |attachment, _filename|
        send_data attachment.download, type: 'application/pdf', disposition: disposition, filename: params[:filename]
      end
    end

    def authorize_preview_link!(submission, expiry)
      return if current_user && current_ability.can?(:read, submission)

      configs = submission.account.account_configs.where(key: [AccountConfig::DOWNLOAD_LINKS_AUTH_KEY,
                                                               AccountConfig::DOWNLOAD_LINKS_EXPIRE_KEY])
      require_auth = configs.any? { |config| config.key == AccountConfig::DOWNLOAD_LINKS_AUTH_KEY && config.value }
      raise CanCan::AccessDenied if require_auth
      return if expiry && expiry >= Time.current.to_i
      if expiry.nil? && configs.any? { |config| config.key == AccountConfig::DOWNLOAD_LINKS_EXPIRE_KEY && config.value == false }
        return
      end

      raise CanCan::AccessDenied
    end

    def disposition
      params[:disposition].presence_in(%w[inline attachment]) || 'inline'
    end
  end
end
