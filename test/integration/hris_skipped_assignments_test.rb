# frozen_string_literal: true

require "test_helper"

# Once the Org Graph feeds Person Development, the sync no longer places
# anyone, yet the integrations page and the MCP titles tool must still name
# what it could not place.
class HrisSkippedAssignmentsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    @employees = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
    ActsAsTenant.with_tenant(@tenant) do
      create(:framework_state)
      e = create(:framework_role, code: "E", name: "Software Engineer")
      em = create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
      create(:framework_level, role_id: e.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      create(:framework_level, role_id: em.role_id, ordinal: 6, code: "EM6", title: "Eng Manager")
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
    end
    sync(@employees)
    assert OrgGraph::PeopleCutover.new(@tenant).run(apply: true).applied
    @tenant.update!(person_development_fed_at: Time.current)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "show an unmapped title and a missing level on the page and through the MCP tool" do
    renamed = @employees.deep_dup
    renamed.find { it["id"] == "bob-001" }.then { it["work"]["title"] = it["humanReadable"]["work"]["title"] = "Chief Vibes Officer" }
    renamed.find { it["id"] == "bob-002" }["humanReadable"]["work"]["customColumns"]["column_test_id"] = "9"

    assert_empty sync(renamed)[:person_development], "the feed keeps both on the assignment they have"

    sign_in @admin.user
    get tenant_integration_path("hris")

    assert_select "[data-unmapped-title='Chief Vibes Officer']"
    assert_select "span", text: "Missing level"

    titles = ActsAsTenant.with_tenant(@tenant) do
      Operations::Integrations::HrisTitles.call(context: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil), params: {})
    end
    by_title = titles[:titles].index_by { it[:title] }
    assert_nil by_title.fetch("Chief Vibes Officer")[:mapping]
    assert_equal [ 9 ], by_title.fetch("Engineering Manager")[:hris_levels]
    assert_equal [ 6 ], titles[:framework_roles].find { it[:code] == "EM" }[:level_ordinals]
  end

  private

  def sync(employees)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:search_people, employees, show_inactive: true)
    adapter.instance_variable_set(:@client, client)
    ActsAsTenant.with_tenant(@tenant) { adapter.sync_people }
  end
end
