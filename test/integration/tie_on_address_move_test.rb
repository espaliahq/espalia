# frozen_string_literal: true

require "test_helper"
require_relative "../support/projection_replay"

# When a login moves off an address a person the tenant admits holds, each of
# its memberships there with no person is tied to that person, so their
# leaving refuses it as it would have while the login carried the address.
class TieOnAddressMoveTest < ActionDispatch::IntegrationTest
  include ProjectionReplayHelpers

  OLD = "alice@example.com"
  NEW = "alice.after@example.com"
  NEWER = "alice.later@example.com"

  setup do
    @home = create(:tenant)
    @invited = create(:tenant)
    @person = ActsAsTenant.with_tenant(@home) { create(:person, tenant: @home, email: OLD) }
    @login = create(:user, email: OLD)
    @linked = ActsAsTenant.with_tenant(@home) { create(:tenant_user, tenant: @home, user: @login, person: @person) }
    @holder = ActsAsTenant.with_tenant(@invited) { create(:person, tenant: @invited, email: OLD) }
    @membership = ActsAsTenant.with_tenant(@invited) { create(:tenant_user, tenant: @invited, user: @login, person: nil) }
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def move(to = NEW) = ActsAsTenant.with_tenant(@home) { @person.reload.update!(email: to) }

  def stream(tenant) = EventStreamNaming.tenant_account_grants_stream(tenant:)

  def tie_events(tenant = @invited)
    Rails.configuration.event_store.read.stream(stream(tenant)).of_type(AccountGrants::Events::AccountTiedToPerson).to_a
  end

  def admitted?(membership) = TenantUser.unscoped.admitted.exists?(membership.id)

  def leave(person) = person.update_columns(status: "inactive")

  should "tie the login's membership with no person to the person there who holds the old address" do
    move

    assert_equal NEW, @login.reload.email
    assert_equal @holder.id, @membership.reload.tied_person_id
    assert_equal({ tenant_user_id: @membership.id, person_id: @holder.id, effective_on: @invited.today.iso8601, reason: "address_moved" },
      tie_events.sole.data)
    assert admitted?(@membership)
  end

  should "return the memberships it ties, and none once they are tied" do
    tie = -> { User.transaction { PersonlessMemberships.new(@invited).tie_moved!(@login.id, OLD) } }

    assert_equal [ @membership.id ], tie.call
    assert_empty tie.call
  end

  should "tie none of its memberships linked to a person" do
    move

    assert_nil @linked.reload.tied_person_id
    assert_empty tie_events(@home)
  end

  should "keep the tie through a second move, and refuse the membership once that person leaves" do
    move
    move(NEWER)

    assert_equal NEWER, @login.reload.email
    assert_equal [ @holder.id ], tie_events.map { it.data[:person_id] }

    leave(@holder)

    assert_not admitted?(@membership)
    assert_not @login.admitted_to?(@invited)
  end

  # As ApplicationController#auto_link_person does it, on a membership not ended.
  def open_tenant
    return unless @membership.reload.user_id

    ActsAsTenant.with_tenant(@invited) { @membership.ensure_person! }
  rescue AccountGrants::Aggregate::LinkRefused
    nil
  end

  context "the login opening the tenant after the move" do
    setup { move }

    should "give the membership no person while the login's address finds someone else, and keep it admitted" do
      assert_no_difference -> { Person.unscoped.where(tenant: @invited).count } do
        assert_nil open_tenant
      end
      assert_nil @membership.reload.person_id
      assert_equal @holder.id, @membership.tied_person_id
      assert admitted?(@membership)
    end

    should "link it to the tied person once their address is the login's" do
      @holder.update_columns(email: NEW)

      assert_equal @holder, open_tenant
      assert_equal @holder.id, @membership.reload.person_id
    end

    should "let an admin link it by hand to someone else" do
      other = ActsAsTenant.with_tenant(@invited) { create(:person, tenant: @invited, email: "other@example.com") }

      ActsAsTenant.with_tenant(@invited) { @membership.reload.link_to!(other, match: :admin) }

      assert_equal other.id, @membership.reload.person_id
    end

    should "let the member open the home page and their settings with no person" do
      @login.update!(password: "password123", password_confirmation: "password123")

      post user_session_path, params: { user: { email: NEW, password: "password123" } }
      post users_tenant_switch_path, params: { tenant_id: @invited.id }
      [ root_path, settings_notifications_path, settings_connected_clients_path ].each do |path|
        get path
        assert_response :success, path
      end
      assert_nil @membership.reload.person_id
    end
  end

  # As notification delivery does it, for someone here who holds the new address.
  def provision
    newcomer = ActsAsTenant.with_tenant(@invited) { create(:person, tenant: @invited, email: NEW) }
    newcomer.ensure_user!
    newcomer
  end

  %i[move sign_in provision leave].permutation.select { it.index(:move) < it.index(:provision) }.each do |steps|
    should "refuse the membership once the holder has left, after #{steps.join(', ')}" do
      newcomer = nil
      steps.each do |step|
        case step
        when :move then move
        when :sign_in then open_tenant
        when :provision then newcomer = provision
        when :leave then leave(@holder)
        end
      end

      # Once the holder has gone, the login can come back only as the newcomer.
      if @login.reload.admitted_to?(@invited)
        assert_operator steps.index(:leave), :<, steps.index(:provision)
        assert_equal newcomer.id, TenantUser.unscoped.where(tenant: @invited, user: @login, forgotten_at: nil).sole.person_id
      end
      assert_not_equal newcomer.id, @membership.reload.person_id if steps.index(:provision) < steps.index(:leave)
    end
  end

  should "tie it when the address repair moves the login" do
    ActsAsTenant.with_tenant(@home) { @person.update_columns(email: NEW) }

    assert_equal :followed, LoginAddressRepair.new(write: true).call([ @login.id ]).sole.outcome

    assert_equal @holder.id, @membership.reload.tied_person_id
  end

  should "tie nothing where no one holds the old address" do
    @holder.update_columns(email: "someone.else@example.com")

    move

    assert_empty tie_events
    assert_nil @membership.reload.tied_person_id
  end

  should "tie nothing to a holder the tenant no longer admits" do
    leave(@holder)

    move

    assert_empty tie_events
  end

  should "never admit a membership a tie already refused" do
    gone = ActsAsTenant.with_tenant(@invited) { create(:person, tenant: @invited, email: "gone@example.com") }
    ActsAsTenant.with_tenant(@invited) do
      AccountGrants::Repository.new.with_grants do |grants|
        grants.tie_account(tenant_user_id: @membership.id, person_id: gone.id, effective_on: @invited.today)
      end
    end
    leave(gone)
    assert_not admitted?(@membership)

    move

    assert_equal gone.id, @membership.reload.tied_person_id
    assert_equal [ gone.id ], tie_events.map { it.data[:person_id] }
    assert_not admitted?(@membership)
  end

  should "tie nothing the grants stream links to a person before the table hears of it" do
    ActsAsTenant.with_tenant(@invited) { @membership.link_to!(@holder, match: :admin) }
    @membership.update_columns(person_id: nil)

    move

    assert_empty tie_events
  end

  should "rebuild the tie a live run wrote" do
    move
    leave(@holder)
    before = snapshot_read_models(AccountGrants::Projections::AccountFlags, @invited)
    assert_equal [ @holder.id ], before[:tenant_users].filter_map { it["tied_person_id"] }

    TenantUser.unscoped.where(tenant_id: @invited.id).update_all(tied_person_id: nil)
    AccountGrants::Projections::AccountFlags.reset!(tenant: @invited)
    Projections::Replayer.replay(projection_class: AccountGrants::Projections::AccountFlags, tenant: @invited)

    assert_equal before, snapshot_read_models(AccountGrants::Projections::AccountFlags, @invited)
    assert_not admitted?(@membership)
  end
end
