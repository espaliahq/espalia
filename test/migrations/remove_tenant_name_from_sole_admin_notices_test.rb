# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261226040337_remove_tenant_name_from_sole_admin_notices")

class RemoveTenantNameFromSoleAdminNoticesTest < ActiveSupport::TestCase
  def stored(type, params)
    event = Noticed::Event.create!(type:, params: {})
    Noticed::Event.where(id: event.id).update_all([ "params = ?::jsonb", params.to_json ])
    event
  end

  def params_of(event) = JSON.parse(Noticed::Event.connection.select_value(Noticed::Event.where(id: event.id).select("params::text").to_sql))

  def all_rows = Noticed::Event.connection.select_rows("SELECT id, updated_at::text, params::text FROM noticed_events ORDER BY id")

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { RemoveTenantNameFromSoleAdminNotices.new.migrate(direction) }
  end

  setup do
    @tenant = create(:tenant, name: "Acme Robotics")
  end

  should "remove the name and its symbol key from an only-admin notice and keep its organisation" do
    event = stored("SoleAdminNotifier", { "tenant_id" => @tenant.id, "tenant_name" => "Acme Robotics",
                                          "_aj_symbol_keys" => %w[tenant_id tenant_name] })

    migrate(:up)

    assert_equal({ "tenant_id" => @tenant.id, "_aj_symbol_keys" => %w[tenant_id] }, params_of(event))
  end

  should "still name the organisation from its id once the name is gone" do
    user = create(:user)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user:, role: :admin, person: create(:person, tenant: @tenant)) }
    user.update_notification_preference(:sole_admin, in_app: true, slack: false)
    ActsAsTenant.with_tenant(@tenant) { SoleAdminNotifier.with(tenant_id: @tenant.id, tenant_name: "Acme Robotics").deliver(user) }

    migrate(:up)

    notice = Noticed::Notification.where(recipient: user).sole
    assert_not notice.event.reload.params.key?(:tenant_name)
    assert_equal "You're the only admin of Acme Robotics", notice.inbox_title
  end

  should "remove a name stored without symbol keys and add none" do
    event = stored("SoleAdminNotifier", { "tenant_id" => @tenant.id, "tenant_name" => "Acme Robotics" })

    migrate(:up)

    assert_equal({ "tenant_id" => @tenant.id }, params_of(event))
  end

  should "leave another notifier's tenant_name param alone" do
    other = { "tenant_id" => @tenant.id, "tenant_name" => "Acme Robotics", "_aj_symbol_keys" => %w[tenant_id tenant_name] }
    event = stored("HrisLeavingsHeldNotifier", other)

    migrate(:up)

    assert_equal other, params_of(event)
  end

  should "change nothing on a second run, on the way down, or when no notice holds a name" do
    untouched = stored("SoleAdminNotifier", { "tenant_id" => @tenant.id, "_aj_symbol_keys" => %w[tenant_id] })
    stripped = stored("SoleAdminNotifier", { "tenant_id" => @tenant.id, "tenant_name" => "Acme Robotics",
                                             "_aj_symbol_keys" => %w[tenant_id tenant_name] })

    migrate(:up)
    before = all_rows
    migrate(:up)
    migrate(:down)

    assert_equal before, all_rows
    assert_equal({ "tenant_id" => @tenant.id, "_aj_symbol_keys" => %w[tenant_id] }, params_of(untouched))
    assert_equal({ "tenant_id" => @tenant.id, "_aj_symbol_keys" => %w[tenant_id] }, params_of(stripped))
  end

  should "run on a table with no notices" do
    Noticed::Event.delete_all

    assert_nothing_raised { migrate(:up) }
    assert_equal 0, Noticed::Event.count
  end
end
