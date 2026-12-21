# frozen_string_literal: true

require "test_helper"

class Hris::StoredFieldReportTest < ActiveSupport::TestCase
  class FixtureAdapter < Hris::BaseAdapter
    attr_reader :fetches

    def provider_name = "hibob"

    def fetch_field_catalogue
      @fetches = fetches.to_i + 1
      [
        Hris::Field.new(id: "work.customColumns.column_test_id", name: "Level", kind: :list, category: "work", field_type: "list"),
        Hris::Field.new(id: "work.department", name: "Department", kind: :list, category: "work", field_type: "list"),
        Hris::Field.new(id: "home.city", name: "City", kind: :text, category: "home", field_type: "text"),
        Hris::Field.new(id: "work.startDate", name: "Start date", kind: :text, category: "work", field_type: "date")
      ]
    end

    def read_field(*) = raise("the report must read no values")
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      OrgFactProvider.create!(fact: "department", provider: "hibob", effective_on: Date.current, fields: { "department" => "work.department" })
      OrgFactProvider.create!(fact: "site", provider: "hibob", effective_on: Date.current, fields: { "site" => "home.city" })
      OrgFactProvider.create!(fact: "manager", provider: "espalia", effective_on: Date.current, fields: { "manager" => "work.startDate" })
      @level = OrgTaxonomyLevel.create!(id: SecureRandom.uuid, name: "Senior", position: 0, effective_on: Date.current,
                                        provider: "hibob", provider_field: "work.missing")
      OrgTaxonomyLevel.create!(id: SecureRandom.uuid, name: "Own", position: 1, effective_on: Date.current)
    end
    @adapter = FixtureAdapter.new(@tenant)
    @report = Hris::StoredFieldReport.new(@tenant, adapter: @adapter)
  end

  should "list each field this HRIS was told to read, and whether a level or fact may use it" do
    rows = @report.rows.to_h { [ it.source, [ it.field_id, it.selectable? ] ] }

    assert_equal({
      "integrations level_field" => [ "work.customColumns.column_test_id", true ],
      "fact department.department" => [ "work.department", true ],
      "fact site.site" => [ "home.city", false ],
      "level #{@level.id}" => [ "work.missing", false ]
    }, rows)
  end

  should "count the catalogue by category and type" do
    assert_equal({ %w[home text] => 1, %w[work date] => 1, %w[work list] => 2 }, @report.catalogue_counts)
  end

  should "print ids, categories and types, never a field's name" do
    lines = @report.lines

    assert_includes lines, "stored fact site.site home.city category=home type=text selectable=no"
    assert_includes lines, "stored level #{@level.id} work.missing category=- type=- selectable=no (not in the catalogue)"
    assert_includes lines, "catalogue category=work type=list fields=2"
    assert_no_match(/Senior|City|Department/, lines.join("\n"))
  end

  should "read the catalogue once, and leave the cache alone" do
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      @report.lines

      assert_equal 1, @adapter.fetches
      assert_nil Rails.cache.read(@adapter.send(:field_catalogue_cache_key))
    end
  end

  should "list a disconnected tenant's stored fields for a provider without an adapter, and none for a blank provider (#841)" do
    @tenant.disconnect_hris!

    Hris::BaseAdapter.stub(:for, ->(*) { raise "no adapter for a disconnected tenant" }) do
      assert_equal [
        [ "integrations level_field", "work.customColumns.column_test_id" ],
        [ "fact department.department", "work.department" ],
        [ "fact site.site", "home.city" ],
        [ "level #{@level.id}", "work.missing" ]
      ], Hris::StoredFieldReport.stored(@tenant, "hibob")
      assert_empty Hris::StoredFieldReport.stored(@tenant, nil)
    end
  end
end
