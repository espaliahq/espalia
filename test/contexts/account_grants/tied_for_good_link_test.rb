# frozen_string_literal: true

require "test_helper"

# A membership tied to someone forgotten, or whose row is gone, has ended:
# every link path refuses it by name. One tied to someone who has only left
# can still be linked.
class AccountGrants::TiedForGoodLinkTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @login = create(:user, email: "moved@example.com")
    @membership = create(:tenant_user, tenant: @tenant, user: @login, person: nil)
    @chosen = create(:person, tenant: @tenant)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "refuse a membership tied to someone forgotten" do
    forgotten = create(:person, tenant: @tenant, status: "inactive")
    forgotten.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    @membership.update_columns(tied_person_id: forgotten.id)

    error = assert_raises(AccountGrants::Aggregate::MembershipEnded) { @membership.link_to!(@chosen, match: :admin) }
    assert_kind_of AccountGrants::Aggregate::LinkRefused, error
    assert_nil @membership.reload.person_id
  end

  should "refuse a membership tied to a person whose row is gone" do
    @membership.update_columns(tied_person_id: SecureRandom.uuid)

    assert_raises(AccountGrants::Aggregate::MembershipEnded) { @membership.link_to!(@chosen, match: :admin) }
    assert_nil @membership.reload.person_id
  end

  should "refuse a membership whose person row was destroyed before the next reconcile" do
    gone = create(:person, tenant: @tenant)
    @membership.link_to!(gone, match: :admin)
    gone.destroy!
    assert_nil @membership.reload.person_id

    assert_raises(AccountGrants::Aggregate::MembershipEnded) { @membership.link_to!(@chosen, match: :admin) }
    assert_nil @membership.reload.person_id
  end

  should "link a membership tied to someone who has only left" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    @membership.update_columns(tied_person_id: leaver.id)

    @membership.link_to!(@chosen, match: :admin)

    assert_equal @chosen.id, @membership.reload.person_id
  end

  should "refuse the sign-in link of a membership tied to someone who has left" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    @membership.update_columns(tied_person_id: leaver.id)

    error = assert_raises(AccountGrants::Aggregate::MembershipRefused) { @membership.link_to!(@chosen, match: :sign_in) }
    assert_kind_of AccountGrants::Aggregate::LinkRefused, error
    assert_nil @membership.reload.person_id
  end

  should "refuse the sign-in link when only the grants stream holds the tie to a leaver" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    AccountGrants::Repository.new.with_grants do |grants|
      grants.link_account(tenant_user_id: @membership.id, person_id: leaver.id, effective_on: @tenant.today, match: "admin")
      grants.unlink_account(tenant_user_id: @membership.id, effective_on: @tenant.today, reason: :cleared)
    end
    @membership.update_columns(person_id: nil, tied_person_id: nil)

    assert_raises(AccountGrants::Aggregate::MembershipRefused) { @membership.link_to!(@chosen, match: :sign_in) }
    assert_nil @membership.reload.person_id
  end

  should "leave a refused membership without a person when a tie lands before the sign-in link" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    @membership.define_singleton_method(:refused_for_tie?) { false }
    handler = AccountGrants::CommandHandler.new
    original = handler.method(:link_account)
    handler.define_singleton_method(:link_account) do |account, person, **kwargs|
      TenantUser.unscoped.where(id: account.id).update_all(tied_person_id: leaver.id)
      original.call(account, person, **kwargs)
    end

    AccountGrants::CommandHandler.stub(:new, handler) { assert_nil @membership.ensure_person! }
    assert_nil @membership.reload.person_id
    assert_not Person.exists?(email: @login.email)
  end

  should "link, at an admin's hand, a membership whose tie only the stream holds until the rebuild" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    AccountGrants::Repository.new.with_grants do |grants|
      grants.link_account(tenant_user_id: @membership.id, person_id: leaver.id, effective_on: @tenant.today, match: "admin")
      grants.unlink_account(tenant_user_id: @membership.id, effective_on: @tenant.today, reason: :cleared)
    end
    @membership.update_columns(person_id: nil, tied_person_id: nil)

    @membership.link_to!(@chosen, match: :admin)

    assert_equal @chosen.id, @membership.reload.person_id
  end

  should "leave a membership tied for good unlinked when the HRIS matches its address" do
    @membership.update_columns(tied_person_id: SecureRandom.uuid)
    create(:person, tenant: @tenant, email: @login.email)

    Hris::Hibob::Adapter.new(@tenant).send(:auto_link_tenant_users)

    assert_nil @membership.reload.person_id
  end
end
