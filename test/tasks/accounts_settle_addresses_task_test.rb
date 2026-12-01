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
    assert_includes output, "would leave #{@account.id} holding, with no person: admin 1, team_planner 1."
    assert_not_includes output, "example.com"
    assert_equal @person.id, @membership.reload.person_id
  end

  should "say which grants it left once it writes" do
    output = run_task("WRITE" => "1")

    assert_includes output, "left #{@account.id} holding, with no person: admin 1, team_planner 1."
    assert_nil @membership.reload.person_id
    assert @membership.team_planner?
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
    assert_includes err, "1 login(s) failed; the rest are listed above."
  ensure
    Rake::Task["accounts:settle_addresses"].reenable
  end

  private

  def run_task(vars = {})
    old = vars.keys.index_with { ENV[it] }
    vars.each { |key, value| ENV[key] = value }
    capture_io { Rake::Task["accounts:settle_addresses"].invoke }.join
  ensure
    Rake::Task["accounts:settle_addresses"].reenable
    old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
