# frozen_string_literal: true

# Each leaver whose stream holds a leaving date that a provider sent before
# its day, projected from the person streams by
# OrgGraph::Projections::UpcomingLeavings. OrgGraph::ApplyUpcomingLeavingsJob reads
# it each hour to find the dates that have come.
class CreateOrgUpcomingLeavings < ActiveRecord::Migration[8.1]
  def change
    create_table :org_upcoming_leavings, id: :uuid, default: nil do |t|
      t.references :tenant, type: :uuid, null: false, foreign_key: true, index: false
      t.uuid :person_id, null: false
      t.date :left_on, null: false
      t.date :upcoming_since, null: false
      t.string :provider, null: false
      t.timestamps
    end
    add_index :org_upcoming_leavings, %i[tenant_id person_id], unique: true
    add_index :org_upcoming_leavings, %i[tenant_id left_on]
  end
end
