# frozen_string_literal: true

# A framework migration can merge two capabilities an item's suggestions were
# dismissed on, by two people. Each dismissal stays its person's, so dismissed
# rows may share a cell; any other status still holds one row per cell.
#
# Rolling back keeps the earliest dismissal at a shared cell and deletes the
# rest, as the projection did before. A rebuild on that release writes the same.
class LetDismissedSuggestionsShareACell < ActiveRecord::Migration[8.1]
  CELL = %i[evidence_id capability_stable_id level_ordinal].freeze
  OLD_INDEX = "idx_evidence_placement_suggestions_cell"
  NEW_INDEX = "idx_evidence_placement_suggestions_open_cell"

  def up
    add_index :evidence_placement_suggestions, CELL, unique: true, where: "status <> 'dismissed'", name: NEW_INDEX,
                                                     if_not_exists: true
    remove_index :evidence_placement_suggestions, name: OLD_INDEX, if_exists: true
  end

  def down
    transaction do
      # Held to the commit, so no projection writes a row between the delete and the index.
      execute "LOCK TABLE evidence_placement_suggestions IN SHARE ROW EXCLUSIVE MODE"
      execute <<~SQL.squish
        DELETE FROM evidence_placement_suggestions AS later
        USING evidence_placement_suggestions AS kept
        WHERE later.evidence_id = kept.evidence_id AND later.capability_stable_id = kept.capability_stable_id
          AND later.level_ordinal = kept.level_ordinal AND later.status = 'dismissed' AND kept.status = 'dismissed'
          AND (later.decided_at, later.id) > (kept.decided_at, kept.id)
      SQL
      add_index :evidence_placement_suggestions, CELL, unique: true, name: OLD_INDEX, if_not_exists: true
      remove_index :evidence_placement_suggestions, name: NEW_INDEX, if_exists: true
    end
  end
end
