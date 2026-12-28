# frozen_string_literal: true

# Rolling back re-adds an empty column; it restores no values.
class RemoveHrisLevelOrdinalFromPeople < ActiveRecord::Migration[8.1]
  def change
    remove_column :people, :hris_level_ordinal, :integer
  end
end
