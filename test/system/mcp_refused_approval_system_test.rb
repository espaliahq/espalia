# frozen_string_literal: true

require "application_system_test_case"

# An approval whose operation refuses to run closes as refused: the page says
# why and offers no second approve.
class McpRefusedApprovalSystemTest < ApplicationSystemTestCase
  include McpRequestCredentialsHelpers

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      framework_id = SecureRandom.uuid_v7
      handler = Frameworks::CommandHandler.new
      handler.create_framework(framework_id, "Eng")
      handler.publish_version(framework_id, "seed")
      application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                             scopes: "read write", confidential: false)
      @approval = as_mcp_call_by(@admin.user, application, tenant: @tenant) do
        Mcp::PendingApproval.create!(tenant: @tenant, user: @admin.user, client_application: application,
                                     operation_class: "Operations::Frameworks::ConfigureScoringThresholds",
                                     arguments: { framework_id:, meeting_expectation_threshold: 1.234 },
                                     expires_at: 1.hour.from_now)
      end
    end
  end

  [ [ "desktop", DESKTOP_SIZE ], [ "phone", MOBILE_SIZE ] ].each do |label, size|
    context "on a #{label}" do
      setup { resize_page_to(*size) }

      should "say why the request was not run and offer no second approve" do
        sign_in_as @admin.user
        visit mcp_approval_path(@approval)
        click_button_with_js_fallback "Approve", expect_text: "Not run:"

        assert_selector "[role=alert]", text: /Not run: .*must be below 1000/
        assert_text "refused"
        assert_no_button "Approve"
        assert_no_sideways_overflow
      end
    end
  end
end
