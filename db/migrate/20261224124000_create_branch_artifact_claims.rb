# frozen_string_literal: true

class CreateBranchArtifactClaims < ActiveRecord::Migration[8.1]
  def change
    create_table :branch_artifact_claims do |t|
      t.references :submitter, null: false, foreign_key: { on_delete: :cascade }
      t.string :kind, null: false
      t.string :processing_token
      t.datetime :processing_started_at
      t.timestamps
    end

    add_index :branch_artifact_claims, %i[submitter_id kind], unique: true
  end
end
