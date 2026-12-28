# frozen_string_literal: true

require "test_helper"

class Views::Tenant::OrgGraph::StaleFlagTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant, time_zone: "Pacific/Auckland")
    @org = build_org_graph(@tenant)
  end

  should "say when a fact was last checked on the tenant's day" do
    day = Date.current + 1
    age = ActsAsTenant.with_tenant(@tenant) do
      OrgFactAge.find_by!(person_id: @org[:cyril].id, fact: "membership", unit_id: @org[:checkout])
                .tap { it.update_columns(checked_at: day.to_time(:utc) + 20.hours) }
    end

    html = ActsAsTenant.with_tenant(@tenant) do
      controller = ApplicationController.new
      controller.request = ActionDispatch::TestRequest.create
      controller.view_context.render(Views::Tenant::OrgGraph::StaleFlag.new(ages: [ age ], person: @org[:cyril], subject: "membership", confirm: false))
    end

    assert_includes html, "Not confirmed since #{(day + 1).strftime('%-d %b %Y')}"
  end
end
