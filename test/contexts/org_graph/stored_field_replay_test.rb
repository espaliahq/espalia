# frozen_string_literal: true

require "test_helper"

# Fields stored before the work-field rule replay as they were. The rule is
# checked where a field is chosen and on each sync, never on an event.
class OrgGraph::StoredFieldReplayTest < ActiveSupport::TestCase
  PAY_GRADE = "payroll.salary.grade"
  PAY_BASE = "payroll.salary.base"

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @level = SecureRandom.uuid_v7
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      structure.define_taxonomy([ { level_id: @level, name: "Grade" } ], effective_on: "2026-01-01")
      structure.set_level_provider(@level, "hibob", field: PAY_GRADE, effective_on: "2026-01-01")
      structure.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: PAY_BASE }, effective_on: Date.current)
    end
  end

  should "rebuild a level's and a fact's stored field without asking the HRIS" do
    Hris::BaseAdapter.stub(:for, ->(*) { flunk "a replay asked the HRIS" }) do
      [ OrgGraph::Projections::Structure, OrgGraph::Projections::History ].each do |projection|
        as_tenant { projection.reset!(tenant: @tenant) }
        Projections::Replayer.replay(projection_class: projection, tenant: @tenant)
      end
    end

    as_tenant do
      assert_equal [ "hibob", PAY_GRADE ], OrgTaxonomyLevel.find(@level).then { [ it.provider, it.provider_field ] }
      assert_equal({ "cost_centre" => PAY_BASE }, OrgFactProvider.find_by!(fact: "cost_centre").fields)
    end
  end

  private

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
