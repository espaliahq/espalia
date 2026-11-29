# frozen_string_literal: true

require "test_helper"

# Pages render as the impersonated member, but the cable connection belongs to
# the signed-in admin, so live updates follow the admin's own rights.
class LiveStreamsWhileImpersonatingTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @admin = create(:user, password: "password123")
    @member = create(:user, email: "jamie.rivera@example.com", password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin, role: :admin)
      @member_membership = create(:tenant_user, tenant: @tenant, user: @member)
    end
  end

  should "keep the bell on the admin's own account" do
    sign_in @admin
    post impersonation_path, params: { tenant_user_id: @member_membership.id }
    get root_path

    assert_response :success
    assert_select "[role=status]", { text: /Viewing as\s+Jamie Rivera/ }, "impersonation did not start"

    assert_equal [ [ "notifications", @admin.to_gid_param ] ], signed_parts(Live::NotificationsChannel)
  end

  private

  def signed_parts(channel)
    Nokogiri::HTML(response.body).css("turbo-cable-stream-source[channel='#{channel.name}']").map do |source|
      channel.verifier.verified(source["signed-stream-name"])
    end
  end
end
