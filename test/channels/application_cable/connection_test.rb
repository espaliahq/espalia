# frozen_string_literal: true

require "test_helper"

class ApplicationCable::ConnectionTest < ActionCable::Connection::TestCase
  include ForgottenMembershipHelpers

  setup do
    @tenant = create(:tenant)
    @account = create(:user)
    @membership = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @account) }
  end

  should "reject a connection with no signed-in account" do
    assert_reject_connection { connect env: { "warden" => signed_in(nil) } }
    assert_reject_connection { connect }
  end

  should "accept a member" do
    connect env: { "warden" => signed_in(@account) }

    assert_equal @account, connection.current_user
  end

  should "reject an account with no membership left" do
    ActsAsTenant.without_tenant { @membership.destroy! }

    assert_reject_connection { connect env: { "warden" => signed_in(@account) } }
  end

  should "reject an account whose only membership was forgotten" do
    forget_membership!(@membership)

    assert_reject_connection { connect env: { "warden" => signed_in(@account.reload) } }
  end

  should "reject an account whose person has left, and admit it again on return" do
    person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @account.email, status: "inactive") }
    @membership.update_column(:person_id, person.id)

    assert_reject_connection { connect env: { "warden" => signed_in(@account) } }

    person.update_column(:status, "active")
    connect env: { "warden" => signed_in(@account) }
    assert_equal @account, connection.current_user
  end

  should "reject an account Devise refuses a session" do
    refusing = Object.new.tap { |w| w.define_singleton_method(:user) { |_scope| throw :warden, scope: :user, message: :account_needs_attention } }

    assert_reject_connection { connect env: { "warden" => refusing } }
  end

  private

  def signed_in(user)
    Struct.new(:account) { def user(_scope) = account }.new(user)
  end
end
