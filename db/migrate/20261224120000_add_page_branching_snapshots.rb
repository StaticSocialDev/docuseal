# frozen_string_literal: true

class AddPageBranchingSnapshots < ActiveRecord::Migration[8.1]
  def change
    add_column :templates, :page_branching, :text
    add_column :submissions, :template_page_branching, :text
  end
end
