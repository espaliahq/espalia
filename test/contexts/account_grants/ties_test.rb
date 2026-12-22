# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"

# A membership unlinked from its person stays tied to them, so their leaving
# refuses it whatever address its login carries.
class AccountGrants::TiesTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers

  PROJECTION = AccountGrants::Projections::AccountFlags

  setup do
    @tenant = create(:tenant)
    as_tenant do
      @ada = create(:person, tenant: @tenant, email: "ada@example.com")
      @bo = create(:person, tenant: @tenant, email: "bo@example.com")
      @account = create(:tenant_user, tenant: @tenant, user: create(:user, email: "ada@example.com"))
      @account.link_to!(@ada, match: :admin)
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def stream = EventStreamNaming.tenant_account_grants_stream(tenant: @tenant)

  def unlink(account, reason)
    as_tenant do
      AccountGrants::Repository.new.with_grants do |grants|
        grants.unlink_account(tenant_user_id: account.id, effective_on: @tenant.today, reason:)
      end
    end
  end

  def tie_by_event(account, person)
    event = AccountGrants::Events::AccountTiedToPerson.new(
      data: { tenant_user_id: account.id, person_id: person.id, effective_on: @tenant.today.iso8601, reason: "address_moved" },
      metadata: { tenant_id: @tenant.id }
    )
    Rails.configuration.event_store.publish(event, stream_name: stream)
  end

  def tie(account) = TenantUser.unscoped.find(account.id).tied_person_id

  def ties = as_tenant { AccountGrants::Repository.new.reading_locked(&:ties) }

  def admitted?(account) = as_tenant { TenantUser.admitted.exists?(account.id) }

  def move_login(account, address) = account.user.update_columns(email: address)

  def leave(person) = person.update_columns(status: "inactive")

  context "an unlink" do
    should "tie the account to its person when reconcile finds the link cleared" do
      unlink(@account, :cleared)

      assert_equal({ @account.id => @ada.id }, ties)
      assert_equal @ada.id, tie(@account)
    end

    should "tie the account to its person when they are forgotten" do
      unlink(@account, :forgotten)

      assert_equal @ada.id, tie(@account)
    end

    should "write no tie when an admin unlinks it, and free one held before" do
      unlink(@account, :cleared)
      as_tenant { @account.reload.link_to!(@bo, match: :admin) }

      as_tenant { AccountGrants::CommandHandler.new.unlink_account(@account.reload) }

      assert_empty ties
      assert_nil tie(@account)
    end

    should "move the tie to the person it last stood for, after a link to someone else" do
      unlink(@account, :cleared)
      as_tenant { @account.reload.link_to!(@bo, match: :admin) }
      assert_equal @ada.id, tie(@account), "a link leaves the tie alone"

      unlink(@account, :cleared)

      assert_equal @bo.id, tie(@account)
      move_login(@account, "elsewhere@example.com")
      leave(@ada)
      assert admitted?(@account), "the earlier person's leaving no longer reaches it"
      leave(@bo)
      assert_not admitted?(@account)
    end
  end

  context "admission" do
    setup do
      unlink(@account, :cleared)
      move_login(@account, "elsewhere@example.com")
    end

    should "admit a tied membership while its person is still here" do
      assert admitted?(@account)
    end

    should "refuse it once its person leaves, whatever address the login carries" do
      leave(@ada)

      assert_not admitted?(@account)
      assert_not @account.user.reload.active_for_authentication?
    end

    should "refuse it once its person is forgotten" do
      @ada.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      assert_not admitted?(@account)
    end

    should "refuse it once its person's row is gone" do
      TenantUser.unscoped.where(id: @account.id).update_all(tied_person_id: SecureRandom.uuid)

      assert_not admitted?(@account)
    end

    should "admit it again when its person returns, and refuse it at a second leaving, with no new tie" do
      written = Rails.configuration.event_store.read.stream(stream).count
      leave(@ada)
      @ada.update_columns(status: "active")
      assert admitted?(@account)

      leave(@ada)

      assert_not admitted?(@account)
      assert_equal written, Rails.configuration.event_store.read.stream(stream).count
    end

    should "keep a global admin signing in, as it keeps them through a leaver's address" do
      @account.user.update_columns(global_admin: true)
      leave(@ada)

      assert_not admitted?(@account)
      assert @account.user.reload.active_for_authentication?
    end

    should "count the tied login among those the person's leaving reaches" do
      as_tenant do
        @account.update_columns(role: "admin")
        assert @ada.reaches_login?(@account.user)
        assert @ada.reaches_admin?
        assert @ada.leaving_ends_every_admin?
      end
    end
  end

  should "leave a membership an admin unlinked admitted at its person's leaving only while its address doesn't name them" do
    as_tenant { AccountGrants::CommandHandler.new.unlink_account(@account.reload) }
    leave(@ada)
    assert_not admitted?(@account), "the login still carries the leaver's address"

    move_login(@account, "elsewhere@example.com")

    assert admitted?(@account)
  end

  context "the stream" do
    should "load with no tie event, as streams written before ties do" do
      assert_empty ties
    end

    should "load with a tie event, and write its tie" do
      unlink(@account, :cleared)
      as_tenant { @account.reload.link_to!(@bo, match: :admin) }
      as_tenant { AccountGrants::CommandHandler.new.unlink_account(@account.reload) }

      tie_by_event(@account, @bo)

      assert_equal({ @account.id => @bo.id }, ties)
      assert_equal @bo.id, tie(@account)
    end
  end

  should "rebuild the ties a live run wrote, after a tie event, an unlink of each reason and a leaving" do
    as_tenant do
      @cleared, @forgotten, @admin, @moved = %w[cy di ed fy].map do |name|
        person = create(:person, tenant: @tenant, email: "#{name}@example.com")
        create(:tenant_user, tenant: @tenant, user: create(:user, email: "#{name}@example.com")).tap { it.link_to!(person, match: :admin) }
      end
    end
    unlink(@cleared, :cleared)
    unlink(@forgotten, :forgotten)
    as_tenant { AccountGrants::CommandHandler.new.unlink_account(@admin.reload) }
    as_tenant { AccountGrants::CommandHandler.new.unlink_account(@moved.reload) }
    tie_by_event(@moved, @ada)
    leave(@ada)
    before = snapshot_read_models(PROJECTION, @tenant)
    assert_equal 3, before[:tenant_users].count { it["tied_person_id"] }

    TenantUser.unscoped.where(tenant_id: @tenant.id).update_all(tied_person_id: nil)
    PROJECTION.reset!(tenant: @tenant)
    Projections::Replayer.replay(projection_class: PROJECTION, tenant: @tenant)

    assert_equal before, snapshot_read_models(PROJECTION, @tenant)
    assert_not admitted?(@moved)
  end
end
