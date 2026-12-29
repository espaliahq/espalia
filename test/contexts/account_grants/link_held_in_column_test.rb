# frozen_string_literal: true

require "test_helper"

# A person another account links to only in the column, as a release before
# the grants stream wrote it there alone, can't be linked again by any match:
# no unique index on person_id stands behind the stream.
class AccountGrants::LinkHeldInColumnTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @held = create(:person, tenant: @tenant, email: "held@example.com")
    @holder = create(:tenant_user, tenant: @tenant, person: @held)
    @other = create(:tenant_user, tenant: @tenant, person: nil)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  %w[sign_in hris_email provisioned admin].each do |match|
    should "refuse a #{match} link to them" do
      assert_raises(AccountGrants::Aggregate::LinkTaken) { @other.link_to!(@held, match:) }

      assert_nil @other.reload.person_id
      assert_equal @held.id, @holder.reload.person_id
    end
  end

  should "ignore a forgotten account's column" do
    @holder.update_columns(forgotten_at: Time.current)

    @other.link_to!(@held, match: :sign_in)

    assert_equal @held.id, @other.reload.person_id
  end

  should "refuse a signing-in account whose address finds them, linking nothing" do
    signing_in = create(:tenant_user, tenant: @tenant, person: nil, user: create(:user, email: @held.email))

    assert_raises(AccountGrants::Aggregate::LinkTaken) { signing_in.ensure_person! }
    assert_nil signing_in.reload.person_id
    assert_equal @held.id, @holder.reload.person_id
  end
end
