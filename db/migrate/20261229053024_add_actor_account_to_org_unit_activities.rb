# frozen_string_literal: true

# Names who made a change when they had no person here, as a platform admin may
# not, by the membership they acted through, so the activity feed doesn't credit
# their change to the provider.
class AddActorAccountToOrgUnitActivities < ActiveRecord::Migration[8.1]
  def change
    add_column :org_unit_activities, :actor_account_id, :uuid
    add_column :org_unit_activities, :actor_as_platform_admin, :boolean, null: false, default: false
  end
end
