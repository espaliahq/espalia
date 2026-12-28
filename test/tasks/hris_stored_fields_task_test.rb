# frozen_string_literal: true

require "test_helper"
require "rake"

class HrisStoredFieldsTaskTest < ActiveSupport::TestCase
  class FixtureAdapter < Hris::BaseAdapter
    def provider_name = "hibob"

    def fetch_field_catalogue
      [ Hris::Field.new(id: "work.customColumns.column_test_id", name: "Level", kind: :list, category: "work", field_type: "list") ]
    end
  end

  class NumberFieldAdapter < Hris::BaseAdapter
    def provider_name = "hibob"

    def fetch_field_catalogue
      [ Hris::Field.new(id: "work.customColumns.column_test_id", name: "Level", kind: :text, category: "work", field_type: "number") ]
    end
  end

  class FailingAdapter < Hris::BaseAdapter
    def provider_name = "hibob"
    def fetch_field_catalogue = raise(Hris::Hibob::Errors::ApiError.new(status: 503, body: "response body with someone's name"))
  end

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["hris:stored_fields"].reenable
  end

  def run_task(adapter_class)
    out = nil
    Hris::BaseAdapter.stub(:for, ->(tenant, **) { adapter_class.new(tenant) }) do
      out, = capture_io { Rake::Task["hris:stored_fields"].invoke }
    end
    out
  end

  should "print each connected tenant's stored fields, and skip tenants with no HRIS" do
    connected = create(:tenant, :with_hibob_config)
    unconnected = create(:tenant)

    out = run_task(FixtureAdapter)

    assert_match "[#{connected.id}] stored integrations level_field work.customColumns.column_test_id category=work type=list selectable=yes", out
    assert_match "[#{connected.id}] catalogue category=work type=list fields=1", out
    assert_no_match unconnected.id, out
    assert_match "0 stored field(s) would be refused", out
  end

  should "read and count a connected tenant whose sync is paused" do
    paused = create(:tenant, :with_hibob_config)
    paused.hris_config.sync_enabled = false
    paused.save!

    out = run_task(NumberFieldAdapter)

    assert_match "[#{paused.id}] stored integrations level_field work.customColumns.column_test_id category=work type=number selectable=no", out
    assert_match "1 stored field(s) would be refused", out
  end

  should "name only the error's class when the catalogue can't be read" do
    tenant = create(:tenant, :with_hibob_config)

    out = run_task(FailingAdapter)

    assert_match "[#{tenant.id}] failed: Hris::Hibob::Errors::ApiError", out
    assert_no_match "someone's name", out
    assert_match "0 stored field(s) would be refused among the tenants read; 1 tenant(s) could not be read", out
  end

  should "name a disconnected tenant's unchecked stored fields, and say the total leaves it out (#841)" do
    connected = create(:tenant, :with_hibob_config)
    disconnected = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(disconnected) do
      OrgFactProvider.create!(fact: "department", provider: "hibob", effective_on: Date.current, fields: { "department" => "work.department" })
    end
    disconnected.disconnect_hris!

    out = run_task(FixtureAdapter)

    assert_match "[#{connected.id}] stored integrations level_field", out
    assert_match "[#{disconnected.id}] not connected (provider: hibob): 2 stored field(s) not checked", out
    assert_no_match "[#{disconnected.id}] stored", out
    assert_match "0 stored field(s) would be refused among the tenants read; 1 tenant(s) not connected, so not checked", out
  end

  should "say nothing of a disconnected tenant with no stored fields (#841)" do
    tenant = create(:tenant, :with_hibob_config)
    tenant.hris_config.level_field_id = nil
    tenant.save!
    tenant.disconnect_hris!

    out = run_task(FixtureAdapter)

    assert_no_match tenant.id, out
    assert_equal "0 stored field(s) would be refused\n", out
  end

  should "count the stored fields of a tenant whose provider was cleared, and not call the total read (#841)" do
    tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(tenant) do
      OrgFactProvider.create!(fact: "department", provider: "hibob", effective_on: Date.current, fields: { "department" => "work.department" })
    end
    tenant.disconnect_hris!
    tenant.update_columns(hris_config: HrisConfig.new(tenant.hris_config.attributes.merge("provider" => nil)))

    out = run_task(FixtureAdapter)

    assert_match "[#{tenant.id}] not connected (provider: none): 2 stored field(s) not checked", out
    assert_match "No connected tenant was read; 1 tenant(s) not connected, so not checked", out
  end
end
