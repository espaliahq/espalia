# frozen_string_literal: true

require "test_helper"

# An account's role as events on the grants stream (#540).
class AccountGrants::RolesTest < ActiveSupport::TestCase
  ROLE_EVENTS = [ AccountGrants::Events::AccountRoleSet, AccountGrants::Events::AccountRoleRemoved ].freeze

  setup do
    @tenant = create(:tenant)
    as_tenant do
      @actor = create(:person, tenant: @tenant)
      @ada = account(:admin)
      @bo = account(:admin)
      @cy = account(:member)
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def account(role) = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant), role:)

  def handler = AccountGrants::CommandHandler.new

  # @return [Array<String>] the users sent a SoleAdminNotifier notice for this tenant
  def sole_admin_recipient_ids
    events = Noticed::Event.where(type: "SoleAdminNotifier").where("params->>'tenant_id' = ?", @tenant.id)
    Noticed::Notification.where(event_id: events.select(:id)).pluck(:recipient_id)
  end

  def roles = as_tenant { AccountGrants::Repository.new.reading_locked(&:roles) }

  def role_events(stream = EventStreamNaming.tenant_account_grants_stream(tenant: @tenant))
    Rails.configuration.event_store.read.stream(stream).of_type(ROLE_EVENTS).to_a
  end

  def column(account) = TenantUser.unscoped.find(account.id).role

  def reconcile = AccountGrants::RoleReconciliation.new(@tenant).call

  def outlives!(ids) = as_tenant do
    admitted = TenantUser.admitted.pluck(:id)
    AccountGrants::Repository.new.reading_locked { it.ensure_an_admin_outlives!(ids, admitted:) }
  end

  context "set_role" do
    should "record the roles the table holds before the change, then the change with its actor" do
      as_tenant { handler.set_role(@cy, :admin, set_by_id: @actor.id) }

      assert_equal({ @ada.id => "admin", @bo.id => "admin", @cy.id => "admin" }, roles)
      last = role_events.last
      assert_equal({ tenant_user_id: @cy.id, person_id: @cy.person_id, role: "admin", effective_on: @tenant.today.iso8601,
                     set_by_id: @actor.id, already_held: false }, last.data)
      assert_equal [ true, true, true, false ], role_events.map { it.data[:already_held] }
      assert_equal "admin", column(@cy)
    end

    should "write nothing for the role an account already has" do
      as_tenant { handler.set_role(@cy, :member) }

      assert_equal 3, role_events.size
      assert(role_events.all? { it.data[:already_held] })
    end

    should "demote an admin while another remains, and refuse to demote the last" do
      as_tenant { handler.set_role(@ada, :member) }
      assert_equal "member", column(@ada)

      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.set_role(@bo, :member) } }
      assert_equal "admin", column(@bo)
    end

    should "not count an admin whose account was destroyed or forgotten" do
      as_tenant { handler.set_role(@cy, :member) }
      as_tenant { @ada.destroy! }

      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.set_role(@bo, :member) } }

      as_tenant { handler.set_role(@cy, :admin) }
      TenantUser.where(id: @cy.id).update_all(person_id: nil, user_id: nil, forgotten_at: Time.current)
      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.set_role(@bo, :member) } }
      assert_equal "admin", column(@cy), "a forgotten account's row is left as it is"
    end

    should "count only the admins the tenant still admits" do
      as_tenant { @ada.person.update!(status: "inactive") }

      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.set_role(@bo, :member) } }

      as_tenant { handler.set_role(@ada, :member) }
      assert_equal [ "member", "admin" ], [ column(@ada), column(@bo) ]
    end

    should "act on a role the previous release wrote straight to the column" do
      as_tenant { handler.set_role(@cy, :member) }
      @bo.update_columns(role: "member")

      assert_raises(AccountGrants::Aggregate::LastAdmin) { as_tenant { handler.set_role(@ada, :member) } }
      assert_equal "admin", column(@ada)
    end

    should "refuse a role it doesn't know" do
      assert_raises(ArgumentError) { as_tenant { handler.set_role(@cy, :owner) } }
    end
  end

  context "a tenant whose admins have all left" do
    setup { as_tenant { [ @ada, @bo ].each { it.person.update!(status: "inactive") } } }

    should "demote a leaver admin and promote a member" do
      as_tenant do
        reconcile
        handler.set_role(@ada, :member)
        handler.set_role(@cy, :admin)
        handler.set_role(@bo, :member)
      end

      assert_equal [ "member", "member", "admin" ], [ column(@ada), column(@bo), column(@cy) ]
    end

    should "record the tenant as having no admitted admin at a role change, and clear it once one is promoted" do
      as_tenant do
        reconcile
        handler.set_role(@ada, :member)
        assert HrisSyncIssue.exists?(kind: "no_admin")

        handler.set_role(@cy, :admin)
        assert_not HrisSyncIssue.exists?(kind: "no_admin")
      end
    end

    should "keep a role change that stands when checking for an admitted admin fails" do
      reported = []
      failing = ->(*) { raise ActiveRecord::StatementInvalid, "the check failed" }

      as_tenant do
        reconcile
        HrisSyncIssue.stub(:create_or_find_by!, failing) do
          Rails.error.stub(:report, ->(error, **options) { reported << [ error, options ] }) do
            handler.set_role(@ada, :member)
          end
        end
      end

      assert_equal "member", column(@ada)
      error, options = reported.sole
      assert_instance_of ActiveRecord::StatementInvalid, error
      assert_equal [ true, { tenant_id: @tenant.id } ], [ options[:handled], options[:context] ]
    end

    should "let any account go, since none is an admitted admin" do
      as_tenant { reconcile }

      assert_nil outlives!([ @ada.id, @bo.id ])
      assert_nil outlives!([ @cy.id ])
    end

    should "hold back only the accounts that take the last admitted admin" do
      as_tenant { reconcile && handler.set_role(@cy, :admin) }

      assert_nil outlives!([ @ada.id, @bo.id ])
      assert_raises(AccountGrants::Aggregate::LastAdmin) { outlives!([ @ada.id, @cy.id ]) }
    end
  end

  should "record a new account's role without reading the others" do
    as_tenant do
      dee = account(:member)
      handler.record_new_account(dee, set_by_id: @actor.id)

      assert_equal({ dee.id => "member" }, roles)
      assert_equal @actor.id, role_events.sole.data[:set_by_id]
    end
  end

  should "tell an admin they are the only one once a new member's account is recorded" do
    as_tenant do
      @bo.update_columns(role: "member", person_id: nil)
      @cy.update_columns(person_id: nil)
      handler.record_new_account(account(:member))

      assert_equal @ada.user_id, HrisSyncIssue.find_by!(kind: "one_admin").user_id
    end
    assert_equal [ @ada.user_id ], sole_admin_recipient_ids
  end

  context "RoleReconciliation" do
    should "record each live role as already held, and nothing when run again" do
      assert_equal 3, reconcile.added
      assert(role_events.all? { it.data[:already_held] && it.data[:set_by_id].nil? })

      assert_equal 0, reconcile.added + reconcile.removed
    end

    should "record a role changed outside the events, and a destroyed account's as removed" do
      reconcile
      @cy.update_columns(role: "admin")
      id, person_id = @bo.id, @bo.person_id
      as_tenant { @bo.destroy! }

      report = reconcile
      assert_equal [ 1, 1 ], [ report.added, report.removed ]
      assert_equal({ @ada.id => "admin", @cy.id => "admin" }, roles)
      assert_equal({ tenant_user_id: id, person_id:, effective_on: @tenant.today.iso8601, removed_by_id: nil }, role_events.last.data)
    end
  end

  context "the projection" do
    should "keep a role the stream doesn't record through a reset, and set the ones it does" do
      as_tenant { handler.record_new_account(@cy) }
      @cy.update_columns(role: "admin")
      @ada.update_columns(role: "member")

      AccountGrants::Projections::AccountFlags.reset!(tenant: @tenant)

      assert_equal [ "member", "admin", "member" ], [ @ada, @bo, @cy ].map { column(it) }
    end
  end

  should "write nothing to the old stream" do
    as_tenant { handler.set_role(@cy, :admin) }
    as_tenant { handler.add(:team_planner, @cy) }

    assert_empty Rails.configuration.event_store.read.stream(EventStreamNaming.account_grants_stream(tenant: @tenant)).to_a
  end
end
