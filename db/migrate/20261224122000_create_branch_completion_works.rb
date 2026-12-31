# frozen_string_literal: true

class CreateBranchCompletionWorks < ActiveRecord::Migration[8.1]
  def change
    create_table :branch_completion_works do |t|
      t.references :submitter, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      # Every completion must explicitly say whether it is the last signer.
      t.boolean :is_last, null: false # rubocop:disable Rails/ThreeStateBooleanColumn
      t.datetime :finished_at
      t.timestamps
    end
  end
end
