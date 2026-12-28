# frozen_string_literal: true

require "test_helper"

# An account's link to its person as events on the grants stream (#539 2b).
class AccountGrants::LinksTest < ActiveSupport::TestCase
  LINK_EVENTS = [ AccountGrants::Events::AccountLinkedToPerson, AccountGrants::Events::AccountUnlinkedFromPerson ].freeze

  setup do
    @tenant = create(:tenant)
    as_tenant do
      @actor = create(:person, tenant: @tenant)
      @ada = create(:person, tenant: @tenant)
      @bo = create(:person, tenant: @tenant)
      @account = create(:tenant_user, tenant: @tenant, person: nil)
      @other = create(:tenant_user, tenant: @tenant, person: nil)
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def handler = AccountGrants::CommandHandler.new

  # @return [Array<String>] the users sent a SoleAdminNotifier notice for this tenant
  def sole_admin_recipient_ids
    events = Noticed::Event.where(type: "SoleAdminNotifier").where("params->>'tenant_id' = ?", @tenant.id)
    Noticed::Notification.where(event_id: events.select(:id)).pluck(:recipient_id)
  end

  def links = as_tenant { AccountGrants::Repository.new.reading_locked(&:links) }

  def link_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant)).of_type(LINK_EVENTS).to_a
  end

  def column(account) = TenantUser.unscoped.find(account.id).person_id

  def today = @tenant.today.iso8601

  context "ensure_person!" do
    setup { @account.user.update_columns(email: "ada@example.com") }

    should "link an active person found by email who has never signed in" do
      @ada.update_columns(email: "ada@example.com")

      assert_equal @ada, as_tenant { @account.ensure_person! }
      assert_equal @ada.id, column(@account)
      assert_equal "sign_in", link_events.sole.data[:match]
    end

    should "refuse a person found by email who has left, and create no other" do
      @ada.update_columns(email: "ada@example.com", status: "inactive")

      assert_no_difference -> { Person.unscoped.count } do
        assert_raises(AccountGrants::Aggregate::PersonLeft) { as_tenant { @account.ensure_person! } }
      end
      assert_nil column(@account)
      assert_empty link_events
    end

    should "refuse a membership that ended after it was read, and record nothing" do
      @ada.update_columns(email: "ada@example.com")
      TenantUser.unscoped.where(id: @account.id).update_all(user_id: nil, forgotten_at: Time.current)

      assert_raises(AccountGrants::Aggregate::AccountGone) { as_tenant { @account.ensure_person! } }
      assert_empty link_events
    end
  end

  context "link_to!" do
    should "record the link with its match and actor, and write the column" do
      as_tenant { @account.link_to!(@ada, match: :admin, linked_by_id: @actor.id) }

      assert_equal({ @account.id => @ada.id }, links)
      assert_equal({ tenant_user_id: @account.id, person_id: @ada.id, effective_on: today, linked_by_id: @actor.id,
                     match: "admin", already_held: false }, link_events.sole.data)
      assert_equal @ada.id, column(@account)
      assert_equal @ada.id, @account.person_id
      assert_not @account.changed?
    end

    should "write nothing for the link an account already has" do
      as_tenant { 2.times { @account.link_to!(@ada, match: :sign_in) } }

      assert_equal 1, link_events.size
    end

    should "refuse a person another account holds, and an account linked to someone else" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }

      assert_raises(AccountGrants::Aggregate::LinkTaken) { as_tenant { @other.link_to!(@ada, match: :hris_email) } }
      assert_raises(AccountGrants::Aggregate::LinkTaken) { as_tenant { @account.link_to!(@bo, match: :hris_email) } }
      assert_nil column(@other)
      assert_equal @ada.id, column(@account)
    end

    should "refuse a forgotten person" do
      @bo.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, forgotten_at: Time.current)

      assert_raises(AccountGrants::Aggregate::PersonForgotten) { as_tenant { @account.link_to!(@bo, match: :sign_in) } }
      assert_nil column(@account)
    end

    should "refuse a person who has left, as the database holds them" do
      stale = Person.find(@bo.id)
      @bo.update_columns(status: "inactive")

      assert_raises(AccountGrants::Aggregate::PersonLeft) { as_tenant { @account.link_to!(stale, match: :sign_in) } }
      assert_nil column(@account)
      assert_empty link_events
    end

    should "refuse an account that ended after it was read, record nothing, and leave the person free to link" do
      TenantUser.unscoped.where(id: @account.id).update_all(user_id: nil, forgotten_at: Time.current)

      assert_raises(AccountGrants::Aggregate::AccountGone) { as_tenant { @account.link_to!(@ada, match: :hris_email) } }
      assert_empty link_events

      as_tenant { @other.link_to!(@ada, match: :hris_email) }

      assert_equal({ @other.id => @ada.id }, links)
    end

    should "refuse an account another login has taken since it was read" do
      TenantUser.unscoped.where(id: @account.id).update_all(user_id: create(:user).id)

      assert_raises(AccountGrants::Aggregate::AccountGone) { as_tenant { @account.link_to!(@ada, match: :sign_in) } }
      assert_empty link_events
    end

    should "refuse a match it doesn't know" do
      assert_raises(ArgumentError) { as_tenant { @account.link_to!(@ada, match: :guess) } }
    end

    should "act on the link the stream records, whatever the column says" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }
      @account.update_columns(person_id: nil)
      @other.update_columns(person_id: @bo.id)

      assert_raises(AccountGrants::Aggregate::LinkTaken) { as_tenant { @other.link_to!(@ada, match: :sign_in) } }
      as_tenant { @other.link_to!(@bo, match: :sign_in) }

      assert_equal({ @account.id => @ada.id, @other.id => @bo.id }, links)
      assert_equal %w[sign_in sign_in], link_events.map { it.data[:match] }
    end

    should "refuse to link an account whose person was since destroyed, as it is tied for good" do
      as_tenant do
        @account.link_to!(@ada, match: :sign_in)
        Person.find(@ada.id).destroy!
        assert_raises(AccountGrants::Aggregate::MembershipEnded) do
          TenantUser.find(@account.id).link_to!(@bo, match: :sign_in)
        end
      end

      assert_equal %w[sign_in], link_events.map { it.data[:match] || it.data[:reason] }
      assert_nil column(@account)
    end

    should "unlink a person from an account since destroyed, then link another" do
      as_tenant do
        @account.link_to!(@ada, match: :sign_in)
        TenantUser.find(@account.id).destroy!
        @other.link_to!(@ada, match: :sign_in)
      end

      assert_equal({ @other.id => @ada.id }, links)
      assert_equal %w[sign_in account_removed sign_in], link_events.map { it.data[:match] || it.data[:reason] }
      assert_equal @ada.id, column(@other)
    end
  end

  context "the admin checks" do
    setup { @admin = as_tenant { create(:tenant_user, tenant: @tenant, person: @actor, role: :admin) } }

    should "tell the admin they are the only one once a member is linked to a person" do
      as_tenant { @account.link_to!(@ada, match: :admin) }

      assert_equal @admin.user_id, as_tenant { HrisSyncIssue.find_by!(kind: "one_admin").user_id }
      assert_equal [ @admin.user_id ], sole_admin_recipient_ids
    end

    should "clear the one-admin row once that member is unlinked" do
      as_tenant { @account.link_to!(@ada, match: :admin) }
      as_tenant { handler.unlink_account(@account.reload) }

      assert_not as_tenant { HrisSyncIssue.exists?(kind: "one_admin") }
    end
  end

  context "unlink_forgotten" do
    should "unlink every account linked to the person, and return the ones the table holds" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }

      ids = as_tenant { handler.unlink_forgotten(@ada.id) }

      assert_equal [ @account.id ], ids
      assert_empty links
      assert_equal "forgotten", link_events.last.data[:reason]
      assert_nil column(@account)
    end

    should "record a link only the column holds, then unlink it" do
      @other.update_columns(person_id: @ada.id)

      ids = as_tenant { handler.unlink_forgotten(@ada.id) }

      assert_equal [ @other.id ], ids
      assert_equal [ true, "forgotten" ], link_events.map { it.data.key?(:already_held) ? it.data[:already_held] : it.data[:reason] }
      assert_empty links
    end

    should "then refuse to link the person again" do
      as_tenant { @other.link_to!(@ada, match: :sign_in) }
      as_tenant { handler.unlink_forgotten(@ada.id) }

      assert_raises(AccountGrants::Aggregate::PersonForgotten) { as_tenant { @account.link_to!(@ada, match: :admin) } }
    end

    should "refuse when the person's accounts hold every admin the tenant has, and unlink nothing" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }
      @account.update_columns(role: "admin")

      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.unlink_forgotten(@ada.id) } }
      assert_equal @ada.id, column(@account)
      assert_instance_of AccountGrants::Events::AccountLinkedToPerson, link_events.last

      @other.update_columns(role: "admin")
      assert_equal [ @account.id ], as_tenant { handler.unlink_forgotten(@ada.id) }
    end
  end

  context "the projection" do
    should "keep a link the stream doesn't record through a reset, and set the ones it does" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }
      @account.update_columns(person_id: @bo.id)
      @other.update_columns(person_id: @bo.id)

      AccountGrants::Projections::AccountFlags.reset!(tenant: @tenant)

      assert_equal [ @ada.id, @bo.id ], [ column(@account), column(@other) ]
    end

    should "leave the link clear through a reset when the stream's person was destroyed" do
      as_tenant do
        @account.link_to!(@ada, match: :sign_in)
        Person.find(@ada.id).destroy!
      end

      AccountGrants::Projections::AccountFlags.reset!(tenant: @tenant)

      assert_nil column(@account)
    end

    should "leave an account the previous release erased out of a reset, though the stream still links it" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }
      Person.unscoped.where(id: @ada.id).update_all(name: Person::FORMER_MEMBER, email: nil, external_id: nil, forgotten_at: Time.current)
      @account.update_columns(person_id: nil, forgotten_at: Time.current)

      AccountGrants::Projections::AccountFlags.reset!(tenant: @tenant)

      assert_nil column(@account)
    end

    should "clear only the person it unlinked" do
      as_tenant { @account.link_to!(@ada, match: :sign_in) }
      @account.update_columns(person_id: @bo.id)

      as_tenant { handler.unlink_forgotten(@ada.id) }

      assert_equal @bo.id, column(@account)
    end
  end
end
