# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::SourcesTest < ActiveSupport::TestCase
  COUNTRY = "work.customColumns.column_country"
  CATALOGUE = [ [ "work.region", "work", "list" ], [ "work.team", "work", "list" ], [ COUNTRY, "work", "text" ],
                [ "home.city", "home", "text" ], [ "payroll.salary", "payroll", "currency" ] ].map do |id, category, field_type|
    Hris::Field.new(id:, name: id, kind: :text, category:, field_type:)
  end

  # Answers the catalogue as an adapter would; reading anyone's value fails the test.
  FakeAdapter = Struct.new(:error) do
    include Hris::SelectableField

    def catalogue_id(field_id) = Hris::Hibob::Client.field_path(field_id)
    def field_catalogue = error ? raise(error) : CATALOGUE
    def read_field(*, **) = raise("read a value")
  end

  setup do
    @adapter = FakeAdapter.new
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @editor = create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true)
      @member = create(:tenant_user, tenant: @tenant, role: :member)
      @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @department, @team, @empty = Array.new(3) { SecureRandom.uuid_v7 }
      @structure.define_taxonomy([ { level_id: @department, name: "Department", provider: "hibob" },
                                   { level_id: @empty, name: "Region" }, { level_id: @team, name: "Team" } ],
                                 effective_on: "2026-01-01")
      @structure.create_unit(SecureRandom.uuid_v7, "Payments", level_id: @team, effective_on: "2026-01-01")
      @structure.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "work.customColumns.column_1" },
                                                           effective_on: "2026-01-01")
    end
  end

  def call(operation = Operations::OrgGraph::Sources, tenant_user: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      Hris::BaseAdapter.stub(:for, @adapter) do
        operation.call(context: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil), params:)
      end
    end
  end

  context "Sources" do
    should "list every fact with its provider and fields, Espalia's where nobody chose" do
      facts = call[:facts].index_by { it[:fact] }

      assert_equal OrgGraph::StructureAggregate::FACTS, call[:facts].pluck(:fact)
      assert_equal [ "hibob", { "cost_centre" => "work.customColumns.column_1" }, [ "cost_centre" ] ],
        facts["cost_centre"].values_at(:provider, :fields, :mappable_parts)
      assert_equal [ "espalia", {} ], facts["title"].values_at(:provider, :fields)
    end

    should "list the levels top first with their provider, field and live units" do
      levels = call[:levels]

      assert_equal %w[Department Region Team], levels.pluck(:name)
      assert_equal %w[hibob espalia espalia], levels.pluck(:provider)
      assert_equal [ 0, 0, 1 ], levels.pluck(:live_units)
      assert_equal [ [], [], %w[Payments] ], levels.pluck(:live_unit_names)
      assert_equal [ true, true, true ], levels.pluck(:top)
      assert_equal [ [], [ levels.first[:id] ], levels.first(2).pluck(:id) ], levels.pluck(:parent_ids)
    end

    should "name the retired units each level held, so the panel knows which it can't remove" do
      ActsAsTenant.with_tenant(@tenant) do
        [ "Billing", "Atlas", "Billing", "Cobalt", "Delta" ].each do |name|
          unit_id = SecureRandom.uuid_v7
          @structure.create_unit(unit_id, name, level_id: @empty, effective_on: "2026-01-01")
          @structure.retire_unit(unit_id, effective_on: "2026-02-01")
        end
      end

      levels = call[:levels]
      assert_equal [ 0, 4, 0 ], levels.pluck(:retired_units)
      assert_equal [ [], %w[Atlas Billing Cobalt], [] ], levels.pluck(:retired_unit_names)
    end

    should "call a level removable only when Espalia holds it, no unit holds it and another level stays" do
      assert_equal [ false, true, false ], call[:levels].pluck(:removable)
    end

    should "keep the only level" do
      tenant = create(:tenant)
      levels = ActsAsTenant.with_tenant(tenant) do
        admin = create(:tenant_user, tenant:, role: :admin)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .define_taxonomy([ { level_id: SecureRandom.uuid_v7, name: "Team" } ],
                                                          effective_on: "2026-01-01")
        Operations::OrgGraph::Sources.call(context: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil),
                                           params: {})[:levels]
      end

      assert_equal [ false ], levels.pluck(:removable)
    end

    should "say which HRIS is connected, and count stale facts against the threshold" do
      result = call

      assert_equal({ provider: "hibob", label: "HiBob", connected: true }, result[:hris])
      assert_equal({ staleness_days: 90, stale: 0, stale_by_fact: {} }, result[:freshness])
    end

    should "count each fact Espalia holds that nobody changed or confirmed within the threshold" do
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant)
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .record_person(person.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed", title: "Engineer")
      end
      @tenant.update!(org_graph_config: { staleness_days: 30 })

      travel 31.days do
        freshness = call[:freshness]
        assert_equal [ 30, 1, { "title" => 1 } ], freshness.values_at(:staleness_days, :stale, :stale_by_fact)
      end
    end

    should "be open to an Org Graph editor and closed to other members" do
      assert call(tenant_user: @editor)[:facts]
      assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
    end
  end

  context "SetFactProvider" do
    should "hand a fact to the connected HRIS with its fields, then back to Espalia, clearing them" do
      result = call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "hibob", fields: { "country" => COUNTRY })
      assert_equal({ fact: "site", provider: "hibob", fields: { "country" => COUNTRY } }, result)

      assert_equal({ fact: "site", provider: "espalia", fields: {} },
                   call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "espalia"))
    end

    should "keep a fact's fields when its provider is restated without them" do
      call(Operations::OrgGraph::SetFactProvider, fact: "cost_centre", provider: "hibob")

      assert_equal({ "cost_centre" => "work.customColumns.column_1" },
                   ActsAsTenant.with_tenant(@tenant) { OrgFactProvider.find_by(fact: "cost_centre").fields })
    end

    should "refuse a field a fact may not read, or one the HRIS lacks, writing nothing" do
      %w[payroll.salary home.city work.nothing].each do |field|
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "hibob", fields: { "country" => field })
        end

        assert_match(/\Afields: /, error.message)
      end
      assert_nil ActsAsTenant.with_tenant(@tenant) { OrgFactProvider.find_by(fact: "site") }
    end

    should "refuse a field that isn't a string as a parameter, writing nothing" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "hibob", fields: { "country" => 123 })
      end

      assert_match(/\Afields: /, error.message)
      assert_nil ActsAsTenant.with_tenant(@tenant) { OrgFactProvider.find_by(fact: "site") }
    end

    should "accept a padded path, checking and storing it without the padding" do
      result = call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "hibob", fields: { "country" => " #{COUNTRY} " })

      assert_equal({ "country" => COUNTRY }, result[:fields])
      assert_equal({ "country" => COUNTRY }, ActsAsTenant.with_tenant(@tenant) { OrgFactProvider.find_by(fact: "site").fields })
    end

    should "refuse when the HRIS can't list its fields, naming no response" do
      @adapter = FakeAdapter.new(Hris::Hibob::Errors::ApiError.new(status: 503, body: "a body"))

      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "hibob", fields: { "country" => COUNTRY })
      end

      assert_no_match(/body/, error.message)
    end

    should "ask the HRIS for nothing when no field is named, or the fact goes to Espalia" do
      @adapter = FakeAdapter.new(RuntimeError.new("asked the HRIS"))

      assert_nothing_raised do
        call(Operations::OrgGraph::SetFactProvider, fact: "cost_centre", provider: "hibob")
        call(Operations::OrgGraph::SetFactProvider, fact: "cost_centre", provider: "espalia")
      end
    end

    should "let a bug inside the aggregate surface as itself, not as a parameter error" do
      broken = Object.new
      def broken.set_fact_provider(*, **) = raise(FrozenError, "can't modify frozen Hash")

      OrgGraph::StructureCommandHandler.stub(:new, broken) do
        assert_raises(FrozenError) { call(Operations::OrgGraph::SetFactProvider, fact: "site", provider: "espalia") }
      end
    end

    should "refuse an HRIS the tenant hasn't connected, a part no field can supply, and an unknown fact" do
      @tenant.disconnect_hris!
      assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::SetFactProvider, fact: "title", provider: "hibob") }
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetFactProvider, fact: "title", provider: "espalia", fields: { "country" => "x" })
      end
      assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::SetFactProvider, fact: "shoe_size", provider: "espalia") }
    end

    should "refuse a member who is not an Org Graph editor" do
      assert_raises(Pundit::NotAuthorizedError) do
        call(Operations::OrgGraph::SetFactProvider, tenant_user: @member, fact: "title", provider: "hibob")
      end
    end
  end

  context "SetLevelProvider" do
    should "hand an empty level to the connected HRIS with its field, and back" do
      result = call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "hibob", field: "work.region")
      assert_equal [ "hibob", "work.region" ], result.values_at(:provider, :field)

      result = call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "espalia")
      assert_equal [ "espalia", nil ], result.values_at(:provider, :field)
    end

    should "send a level that holds live units to the handover" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: @team, provider: "hibob", field: "work.team")
      end

      assert_match(/hand it over/, error.message)
    end

    should "refuse a field a level may not read, before anything is written" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "hibob", field: "payroll.salary")
      end

      assert_match(/\Afield: .*can't be used/, error.message)
      assert_equal "espalia", ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.find(@empty).provider }
    end

    should "accept a padded field, checking and storing it without the padding" do
      result = call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "hibob", field: " work.region ")

      assert_equal "work.region", result[:field]
    end

    should "refuse an HRIS level with no field to read its units from" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "hibob")
      end

      assert_match(/field/, error.message)
      assert_equal "espalia", OrgTaxonomyLevel.find(@empty).provider
    end

    should "refuse an unknown level, and a field for Espalia" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: SecureRandom.uuid_v7, provider: "espalia")
      end
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "espalia", field: "work.region")
      end
    end

    should "date the change by the tenant's today, behind UTC in its evening" do
      @tenant.update!(time_zone: "America/Los_Angeles")
      travel_to Time.utc(2026, 11, 17, 4) do
        call(Operations::OrgGraph::SetLevelProvider, level_id: @empty, provider: "hibob", field: "work.region")
      end

      assert_equal Date.new(2026, 11, 16), ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.find(@empty).provider_effective_on }
    end

    should "refuse a member who is not an Org Graph editor" do
      assert_raises(Pundit::NotAuthorizedError) do
        call(Operations::OrgGraph::SetLevelProvider, tenant_user: @member, level_id: @empty, provider: "espalia")
      end
    end
  end
end
