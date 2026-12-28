# frozen_string_literal: true

class AddBranchingLockedRouteToSubmissions < ActiveRecord::Migration[8.1]
  def change
    add_column :submissions, :branching_locked_route, :text
  end
end
