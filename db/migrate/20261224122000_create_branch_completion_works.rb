# frozen_string_literal: true

class CreateBranchCompletionWorks < ActiveRecord::Migration[8.1]
  def change
    create_table :branch_completion_works do |t|
      t.references :submitter, null: false, index: { unique: true }, foreign_key: { on_delete: :cascade }
      t.boolean :is_last, null: false
      t.datetime :finished_at
      t.timestamps
    end
  end
end
