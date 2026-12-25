# frozen_string_literal: true

require "test_helper"

# A sync starts by sharing the cut-over lock (PeopleCutover.hold_off), so the
# test asks for it from another connection, outside the cut-over's transaction.
class OrgGraph::PersonDevelopmentCutoverLockingTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
  end

  teardown { purge(@tenant) }

  should "keep a sync from starting until the cut-over commits" do
    cutover = OrgGraph::PersonDevelopmentCutover.new(@tenant)
    feed = cutover.method(:feed!)
    test = self
    during = nil
    cutover.define_singleton_method(:feed!) do |report|
      during = test.sync_could_start?
      feed.call(report)
    end

    assert cutover.run(apply: true).applied

    assert_equal false, during
    assert sync_could_start?
  end

  should "roll back an accepted apply when another connection changes a role code while it runs" do
    hibob = { provider: "hibob", effective_on: "2026-02-01" }
    @tenant.claim_hris_facts!
    ada = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada")
    role, framework_id, before = ActsAsTenant.with_tenant(@tenant) do
      framework = create(:framework_state, tenant: @tenant)
      role = create(:framework_role, tenant: @tenant, code: "E", name: "Software Engineer")
      level = create(:framework_level, tenant: @tenant, role_id: role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      create(:framework_level, tenant: @tenant, role_id: role.role_id, ordinal: 6, code: "E6", title: "Lead SWE")
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people.record_person(ada.id, **hibob, employment_status: "employed", title: "Software Engineer", level: "6")
      PersonDevelopment::CommandHandler.new.assign_to_framework(ada.id, framework.framework_id, role.role_id, level.level_id)
      [ role, framework.framework_id, level.level_id ]
    end
    cutover = OrgGraph::PersonDevelopmentCutover.new(@tenant)
    confirmation = cutover.run(apply: false, accept_feed: true).confirmation
    feed = cutover.method(:feed!)
    test = self
    renamed = nil
    cutover.define_singleton_method(:feed!) do |report|
      renamed = test.send(:in_thread) { FrameworkState::Role.where(id: role.id).update_all(code: "SWE") }.value
      feed.call(report)
    end

    error = assert_raises(OrgGraph::PersonDevelopmentCutover::ChangedSinceDryRun) { cutover.run(apply: true, confirmation:, accept_feed: true) }

    assert_equal :committed, renamed
    assert_equal "SWE", role.reload.code
    assert_match "#{ada.id} changed since the dry run", error.message
    assert_not @tenant.reload.person_development_fed?
    level_id = ActsAsTenant.with_tenant(@tenant) { PersonDevelopment::CommandHandler.new.load(ada.id, framework_id).level_id }
    assert_equal before, level_id
  end

  def sync_could_start?
    key = OrgGraph::PeopleCutover.lock_key(@tenant)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.select_value("SELECT pg_try_advisory_lock_shared(#{key})").tap do |taken|
          connection.select_value("SELECT pg_advisory_unlock_shared(#{key})") if taken
        end
      end
    end.value
  end
end
