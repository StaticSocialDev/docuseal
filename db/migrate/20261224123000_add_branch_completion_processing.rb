# frozen_string_literal: true

class AddBranchCompletionProcessing < ActiveRecord::Migration[8.1]
  def change
    add_column :branch_completion_works, :processing_token, :string
    add_column :branch_completion_works, :processing_started_at, :datetime
    add_column :branch_completion_works, :side_effects_started_at, :datetime
    add_column :branch_completion_works, :recovery_enqueued_at, :datetime
  end
end
