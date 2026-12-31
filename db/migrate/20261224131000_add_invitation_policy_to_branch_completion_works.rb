# frozen_string_literal: true

class AddInvitationPolicyToBranchCompletionWorks < ActiveRecord::Migration[8.1]
  def change
    add_column :branch_completion_works, :send_invitation_email, :boolean, null: false, default: true
  end
end
