# frozen_string_literal: true

# A framework migration can merge two capabilities an item's suggestions were
# dismissed on, by two people. Each dismissal stays its person's, so dismissed
# rows may share a cell; any other status still holds one row per cell.
#
# Rolling back keeps the earliest dismissal at a shared cell and deletes the
# rest. The release before kept the survivor's, which the table no longer
# tells apart, so rebuild the projection there to match its stream.
class LetDismissedSuggestionsShareACell < ActiveRecord::Migration[8.1]
  CELL = %i[evidence_id capability_stable_id level_ordinal].freeze
  OLD_INDEX = "idx_evidence_placement_suggestions_cell"
  NEW_INDEX = "idx_evidence_placement_suggestions_open_cell"
  # Dismissed rows are read by item, which the partial index can't serve.
  LOOKUP_INDEX = "idx_evidence_placement_suggestions_by_cell"

  def up
    add_index :evidence_placement_suggestions, CELL, unique: true, where: "status <> 'dismissed'", name: NEW_INDEX,
                                                     if_not_exists: true
    add_index :evidence_placement_suggestions, CELL, name: LOOKUP_INDEX, if_not_exists: true
    remove_index :evidence_placement_suggestions, name: OLD_INDEX, if_exists: true
  end

  def down
    transaction do
      # Held to the commit, so no projection writes a row between the delete and the index.
      execute "LOCK TABLE evidence_placement_suggestions IN SHARE ROW EXCLUSIVE MODE"
      execute <<~SQL.squish
        DELETE FROM evidence_placement_suggestions
        WHERE id IN (
          SELECT id FROM (
            SELECT id, row_number() OVER (
              PARTITION BY evidence_id, capability_stable_id, level_ordinal ORDER BY decided_at NULLS LAST, id
            ) AS position
            FROM evidence_placement_suggestions
            WHERE status = 'dismissed'
          ) ranked
          WHERE position > 1
        )
      SQL
      add_index :evidence_placement_suggestions, CELL, unique: true, name: OLD_INDEX, if_not_exists: true
      remove_index :evidence_placement_suggestions, name: NEW_INDEX, if_exists: true
      remove_index :evidence_placement_suggestions, name: LOOKUP_INDEX, if_exists: true
    end
  end
end
