# frozen_string_literal: true

# An unrecorded_person issue names a person whose first sign-in the Org Graph
# never recorded: one row per person. Two jobs giving up at once could each
# insert one, so this merges any pair into the oldest row, which keeps the
# earliest first_seen_on and the latest last_seen_on, before the index holds.
#
# Rolling back drops the index and keeps the rows.
class OneUnrecordedPersonHrisSyncIssuePerPerson < ActiveRecord::Migration[8.1]
  INDEX = "index_hris_sync_issues_one_unrecorded_person_per_person"

  def up
    transaction do
      # Held to the commit, so no job writes a row between the merge and the index.
      execute "LOCK TABLE hris_sync_issues IN SHARE ROW EXCLUSIVE MODE"
      execute <<~SQL.squish
        WITH ranked AS (
          SELECT id, tenant_id, person_id,
                 row_number() OVER (PARTITION BY tenant_id, person_id ORDER BY created_at, id) AS position,
                 min(first_seen_on) OVER (PARTITION BY tenant_id, person_id) AS first_seen,
                 max(last_seen_on) OVER (PARTITION BY tenant_id, person_id) AS last_seen,
                 count(*) OVER (PARTITION BY tenant_id, person_id) AS copies
          FROM hris_sync_issues
          WHERE kind = 'unrecorded_person'
        )
        UPDATE hris_sync_issues SET first_seen_on = ranked.first_seen, last_seen_on = ranked.last_seen
        FROM ranked
        WHERE hris_sync_issues.id = ranked.id AND ranked.position = 1 AND ranked.copies > 1
      SQL
      execute <<~SQL.squish
        DELETE FROM hris_sync_issues AS later
        USING hris_sync_issues AS kept
        WHERE later.kind = 'unrecorded_person' AND kept.kind = 'unrecorded_person'
          AND later.tenant_id = kept.tenant_id AND later.person_id = kept.person_id
          AND (later.created_at, later.id) > (kept.created_at, kept.id)
      SQL
      add_index :hris_sync_issues, %i[tenant_id person_id], unique: true, where: "kind = 'unrecorded_person'", name: INDEX,
                                                            if_not_exists: true
    end
  end

  def down
    remove_index :hris_sync_issues, name: INDEX, if_exists: true
  end
end
