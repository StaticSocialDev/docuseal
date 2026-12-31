# frozen_string_literal: true

class AddBranchOwnerToLockEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :lock_events, :branch_processing_token, :string
  end
end
