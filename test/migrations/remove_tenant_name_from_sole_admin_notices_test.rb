# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261225050632_remove_tenant_name_from_sole_admin_notices")

class RemoveTenantNameFromSoleAdminNoticesTest < ActiveSupport::TestCase
  def stored(type, params)
    event = Noticed::Event.create!(type:, params: {})
    Noticed::Event.where(id: event.id).update_all([ "params = ?::jsonb", params.to_json ])
    event
  end

  def params_of(event)
    JSON.parse(Noticed::Event.connection.select_value(Noticed::Event.where(id: event.id).select("params::text").to_sql))
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { RemoveTenantNameFromSoleAdminNotices.new.migrate(direction) }
  end

  should "drop the organisation's name from a stored only-admin notice and keep its organisation" do
    event = stored("SoleAdminNotifier", { "tenant_id" => "t-1", "tenant_name" => "Acme",
                                          "_aj_symbol_keys" => %w[tenant_id tenant_name] })

    migrate(:up)

    assert_equal({ "tenant_id" => "t-1", "_aj_symbol_keys" => %w[tenant_id] }, params_of(event))
    assert_equal({ tenant_id: "t-1" }, Noticed::Event.find(event.id).params)
  end

  should "leave other notices alone, and change nothing on the way down" do
    other = stored("HrisLeavingsHeldNotifier", { "tenant_id" => "t-1", "tenant_name" => "Acme" })

    migrate(:up)
    migrate(:down)

    assert_equal({ "tenant_id" => "t-1", "tenant_name" => "Acme" }, params_of(other))
  end
end
