# frozen_string_literal: true

require "test_helper"
require "rake"

class AccountsSettleAddressesTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @tenant = create(:tenant)
    @account = create(:user, email: "first@example.com")
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: "first@example.com")
      @membership = create(:tenant_user, tenant: @tenant, user: @account, person: @person, role: :admin, team_planner: true)
      create(:tenant_user, tenant: @tenant, user: create(:user), role: :admin)
    end
    @person.update_columns(email: "renamed@example.com")
    create(:user, email: "renamed@example.com")
  end

  should "say on a dry run which grants a login would leave with no person, by id and count, and change nothing" do
    output = run_task

    assert_includes output, "cleared: 1"
    assert_includes output, "cleared #{@account.id}: would leave it holding, with no person: admin 1, team_planner 1."
    assert_no_address output
    assert_equal @person.id, @membership.reload.person_id
  end

  should "say which grants it left once it writes" do
    output = run_task("WRITE" => "1")

    assert_includes output, "cleared #{@account.id}: left it holding, with no person: admin 1, team_planner 1."
    assert_no_address output
    assert_nil @membership.reload.person_id
    assert @membership.team_planner?
  end

  should "say which grants end with the memberships a leaver holding the old address refuses" do
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com", status: "inactive") }

    assert_includes run_task, "cleared #{@account.id}: Would end the memberships a leaver holding its old address refuses, which held: admin 1, team_planner 1."
    assert_includes run_task("WRITE" => "1"), "cleared #{@account.id}: Ended the memberships a leaver holding its old address refuses, which held: admin 1, team_planner 1."
    assert_not_nil TenantUser.unscoped.find(@membership.id).forgotten_at
  end

  should "print every login's id and outcome, a followed one and one with no grants left included" do
    followed = create(:user, email: "moving@example.com")
    unlinked = create(:user, email: "kept@example.com")
    ActsAsTenant.with_tenant(@tenant) do
      mover = create(:person, tenant: @tenant, email: "moving@example.com")
      create(:tenant_user, tenant: @tenant, user: followed, person: mover)
      mover.update_columns(email: "moved@example.com")
      keeper = create(:person, tenant: @tenant, email: "kept@example.com")
      leaver = create(:person, tenant: @tenant, email: "kept@example.com".sub("kept", "left"))
      create(:tenant_user, tenant: @tenant, user: unlinked, person: keeper)
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, user: unlinked, person: create(:person, tenant: other, email: "kept@example.com")) }
      keeper.update_columns(email: leaver.email.sub("left", "gone"))
    end

    output = run_task("WRITE" => "1")

    assert_includes output.lines.map(&:strip), "followed #{followed.id}"
    assert_match(/^  (unlinked|cleared) #{unlinked.id}$/, output)
    assert_no_address output
  end

  should "report a failed login by id, finish the rest and exit non-zero" do
    failure = [ LoginAddressRepair::Result.new(user_id: @account.id, outcome: :failed, error: "ActiveRecord::StatementInvalid") ]
    repair = Struct.new(:results) { def call = results }.new(failure)
    error = nil

    out, err = capture_io do
      LoginAddressRepair.stub(:new, ->(**) { repair }) { error = assert_raises(SystemExit) { Rake::Task["accounts:settle_addresses"].invoke } }
    end

    assert_not error.success?
    assert_includes out, "failed #{@account.id}: ActiveRecord::StatementInvalid"
    assert_no_address out + err
    assert_includes err, "1 login(s) failed; the rest are listed above."
  ensure
    Rake::Task["accounts:settle_addresses"].reenable
  end

  private

  def assert_no_address(output)
    assert_no_match(/[^\s@]+@[^\s@]+/, output)
  end

  def run_task(vars = {})
    old = vars.keys.index_with { ENV[it] }
    vars.each { |key, value| ENV[key] = value }
    capture_io { Rake::Task["accounts:settle_addresses"].invoke }.join
  ensure
    Rake::Task["accounts:settle_addresses"].reenable
    old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
