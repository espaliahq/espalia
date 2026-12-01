# frozen_string_literal: true

require "test_helper"

# An erase and a change to the same person's facts, raced on two connections,
# each stopped partway: the erase once it holds the person's row, the fact
# write once it holds the person's stream and before it writes their row.
class OrgGraph::ForgettingFactWriteLockingTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  SYSTEM = OrgGraph::Authorization::SYSTEM
  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = Date.new(2033, 11, 13)

  # Stops the erase just after it locks the person's row.
  module StopOnceTheRowIsHeld
    private

    def lock_logins(...)
      TwoConnectionRace::Midway.reached!(:erase_holds_the_row)
      super
    end
  end

  # Stops a fact write just before its projection writes the person's row.
  module StopBeforeTheRow
    def call(...)
      TwoConnectionRace::Midway.reached!(:fact_write_before_the_row)
      super
    end
  end

  OrgGraph::Forgetting.prepend(StopOnceTheRowIsHeld)
  OrgGraph::Projections::PeopleColumns.prepend(StopBeforeTheRow)

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM).claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @person = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1")
      people.sync_person(@person.id, **PROVENANCE, employment_status: "employed")
      people.sync_person(@person.id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")
    end
  end

  teardown do
    next if @writers_unconfirmed

    user_id = @admin&.user_id
    purge(@tenant) if @tenant
    User.where(id: user_id).delete_all if user_id
  end

  should "make a title change wait for an erase holding the person's row, then refuse it" do
    erase, title = race_midway(first: -> { forget }, second: -> { change_title }, at: :erase_holds_the_row)

    assert_equal :committed, erase
    # The erase clears the HRIS id, so the HRIS no longer supplies the title.
    assert_equal "espalia supplies title; change it there", title
    assert Person.unscoped.find(@person.id).forgotten?
    assert_equal [ OrgGraph::Events::PersonForgotten ], stream_events.select { [ OrgGraph::Events::TitleChanged, OrgGraph::Events::PersonForgotten ].include?(it.class) }.map(&:class)
  end

  should "make an erase wait for a title change holding the person's stream, then forget them after it" do
    title, erase = race_midway(first: -> { change_title }, second: -> { forget }, at: :fact_write_before_the_row)

    assert_equal [ :committed, :committed ], [ title, erase ]
    assert Person.unscoped.find(@person.id).forgotten?
    assert_equal [ OrgGraph::Events::TitleChanged, OrgGraph::Events::PersonForgotten ],
                 stream_events.select { [ OrgGraph::Events::TitleChanged, OrgGraph::Events::PersonForgotten ].include?(it.class) }.map(&:class)
  end

  private

  def people = OrgGraph::CommandHandler.new(actor: SYSTEM)

  def change_title = people.change_title(@person.id, "Principal Engineer", **PROVENANCE)

  def forget
    requested_by = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    OrgGraph::Forgetting.new(@tenant, hris: nil).forget(@person.id, requested_by:, on: TODAY)
  end

  def stream_events
    ActiveRecord::Base.uncached { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id, tenant: @tenant)).to_a }
  end
end
