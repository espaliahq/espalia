# frozen_string_literal: true

require "test_helper"

# An admin's link refuses a person another account is linked to, or another
# live account with no person is tied to, in the grants stream or only the column.
class AccountGrants::AdminLinkTiedElsewhereTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @holder = create(:person, tenant: @tenant)
    @waiting = create(:tenant_user, tenant: @tenant, person: nil)
    @other = create(:tenant_user, tenant: @tenant, person: nil)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "refuse a person a stream tie names for another account" do
    AccountGrants::Repository.new.with_grants do |grants|
      grants.tie_account(tenant_user_id: @waiting.id, person_id: @holder.id, effective_on: Date.current)
    end

    assert_raises(AccountGrants::Aggregate::PersonTiedElsewhere) { @other.link_to!(@holder, match: :admin) }
    assert_nil @other.reload.person_id
  end

  should "let an admin link a person whose tied account has been removed" do
    create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant), role: :admin)
    AccountGrants::Repository.new.with_grants do |grants|
      grants.tie_account(tenant_user_id: @waiting.id, person_id: @holder.id, effective_on: Date.current)
    end
    @waiting.update_columns(tied_person_id: @holder.id)
    PersonlessMemberships.new(@tenant).remove!(@waiting)

    @other.link_to!(@holder, match: :admin)

    assert_equal @holder.id, @other.reload.person_id
  end

  should "refuse a person only the column ties to another account" do
    @waiting.update_columns(tied_person_id: @holder.id)

    assert_raises(AccountGrants::Aggregate::PersonTiedElsewhere) { @other.link_to!(@holder, match: :admin) }
    assert_nil @other.reload.person_id
  end

  should "refuse a person only the column links to another account" do
    create(:tenant_user, tenant: @tenant, person: @holder)

    assert_raises(AccountGrants::Aggregate::LinkTaken) { @other.link_to!(@holder, match: :admin) }
    assert_nil @other.reload.person_id
  end

  should "let the tied account itself be linked to them" do
    @waiting.update_columns(tied_person_id: @holder.id)

    @waiting.link_to!(@holder, match: :admin)

    assert_equal @holder.id, @waiting.reload.person_id
  end

  should "leave a sign-in's link alone" do
    @waiting.update_columns(tied_person_id: @holder.id)

    @other.link_to!(@holder, match: :sign_in)

    assert_equal @holder.id, @other.reload.person_id
  end
end
