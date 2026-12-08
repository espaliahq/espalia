# frozen_string_literal: true

require "test_helper"
require_relative "../../support/two_connection_race"

# Its person locks are transaction-scoped, so only committed work shows
# whether the rebuild lets one go before it takes the next.
class Projections::ReplayerPeopleColumnsTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  PROJECTION = OrgGraph::Projections::PeopleColumns

  module CountingHeldLocks
    def lock_person(person_id)
      recorder = Thread.current[:person_locks_already_held] or return super
      recorder.push(ActiveRecord::Base.connection.select_value(<<~SQL))
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND mode = 'ExclusiveLock' AND granted AND pid = pg_backend_pid()
      SQL
      super
    end
  end
  OrgGraph::Repository.prepend(CountingHeldLocks)

  setup do
    @tenant = create(:tenant)
    handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    ActsAsTenant.with_tenant(@tenant) do
      create_list(:person, 3, tenant: @tenant).each do |person|
        handler.record_person(person.id, provider: "espalia", effective_on: "2026-02-01", employment_status: "employed", title: "Engineer")
      end
    end
    @tenant.update!(org_graph_people_projected_at: Time.current)
  end

  teardown { purge(@tenant) if @tenant }

  should "let each person's lock go before it takes the next" do
    held = Thread.current[:person_locks_already_held] = []

    Projections::Replayer.rebuild(projection_class: PROJECTION, tenant: @tenant)

    assert_equal [ 0, 0, 0 ], held
  ensure
    Thread.current[:person_locks_already_held] = nil
  end

  should "leave every other test's person locks alone" do
    queries = []
    counting = ->(*, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(counting, "sql.active_record") do
      Projections::Replayer.rebuild(projection_class: PROJECTION, tenant: @tenant)
    end

    assert_empty queries.grep(/pg_locks/)
  end
end
