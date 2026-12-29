# frozen_string_literal: true

# Names who made a change by their login when they had no person here, as a
# platform admin may not, so the activity feed doesn't credit their change to
# the provider.
class AddActorUserToOrgUnitActivities < ActiveRecord::Migration[8.1]
  def change
    add_column :org_unit_activities, :actor_user_id, :uuid
    add_column :org_unit_activities, :actor_as_platform_admin, :boolean, null: false, default: false
  end
end
