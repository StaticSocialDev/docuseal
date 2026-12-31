# frozen_string_literal: true

class AddBranchWorkerSessionToClaims < ActiveRecord::Migration[8.1]
  def change
    %i[branch_completion_works branch_artifact_claims].each do |table|
      add_column table, :worker_protocol, :string
      add_column table, :worker_backend_pid, :integer
    end
  end
end
