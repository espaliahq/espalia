# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class OrgGraph::PersonDevelopmentSweepJobTest < ActiveSupport::TestCase
  include RebuildLock

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze
  # Pinned from the sync's own offboarding, before the sync stopped
  # offboarding, so the sweep keeps writing the events it was proved to match.
  PINNED_EVENTS = Rails.root.join("test/fixtures/files/org_graph/espalia_held_offboarding_events.json")

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    as_tenant do
      @framework = create(:framework_state)
      role = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      @e7 = create(:framework_level, role_id: role.role_id, ordinal: 7, code: "E7", title: "Staff SWE")
      @ada = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada")
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .record_person(@ada.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5")
    end
  end

  should "leave a tenant that is not fed alone" do
    assert_empty sweep
    assert_not held.assigned?
  end

  context "once the tenant is fed" do
    setup { @tenant.update!(person_development_fed_at: Time.current) }

    should "catch up everyone, then find nothing to do on a second run" do
      assert_equal({ assign: 1 }, sweep)
      assert_empty sweep
      assert_equal @e5.level_id, held.level_id
    end

    should "apply a title mapping edited since the last sync" do
      sweep
      @tenant.hris_config.role_mappings = [ HrisRoleMapping.new(hris_titles: [ "Software Engineer" ], framework_role_code: "E", level_ordinal: 7) ]
      @tenant.save!

      assert_equal({ change_level: 1 }, sweep)
      assert_equal @e7.level_id, held.level_id
    end

    should "skip everyone while the assignments rebuild, then catch up" do
      skipped = while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) { sweep }

      assert_equal({ skipped_while_rebuilding: 1 }, skipped)
      assert_not held.assigned?
      replay(@tenant, PersonDevelopment::Projections::CurrentAssessment)
      assert_equal({ assign: 1 }, sweep)
    end

    should "skip a leaver while the assignments rebuild, then offboard them" do
      sweep
      skipped = while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) do
        as_tenant { OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).leave(@ada.id, provider: "hibob", effective_on: "2026-06-30") }
        @ada.update!(status: "inactive")
        sweep
      end

      assert_equal({ skipped_while_rebuilding: 1 }, skipped)
      assert held.assigned?
      replay(@tenant, PersonDevelopment::Projections::CurrentAssessment)
      assert_equal({ unassign: 1 }, sweep)
      assert_not held.assigned?
    end

    should "offboard a leaver whose identifiers were erased before the sweep" do
      sweep
      while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) do
        as_tenant { OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).leave(@ada.id, provider: "hibob", effective_on: "2026-06-30") }
        @ada.update!(status: "inactive")
      end
      replay(@tenant, PersonDevelopment::Projections::CurrentAssessment)
      as_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .forget_person(@ada.id, effective_on: "2026-07-01", reason: "request", requested_by_id: create(:person, tenant: @tenant).id)
        @ada.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, forgotten_at: Time.current)
      end

      assert_equal({ unassign: 1 }, sweep)
      assert_not held.assigned?
      assert_empty sweep
    end
  end

  context "for an inactive person Espalia holds" do
    setup do
      @tenant.update!(person_development_fed_at: Time.current)
      sweep
      as_tenant do
        @other = create(:framework_state)
        @designer = create(:framework_role, code: "D", name: "Designer")
        @d1 = create(:framework_level, role_id: @designer.role_id, ordinal: 1, code: "D1", title: "Designer")
        @carol = create(:person, tenant: @tenant, hris_source: nil)
        @dan = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-dan")
        @erin = create(:person, tenant: @tenant, hris_source: nil)
        [ @carol, @dan, @erin ].each do |person|
          development.assign_to_framework(person.id, @framework.framework_id, @e5.role_id, @e5.level_id)
          development.assign_to_framework(person.id, @other.framework_id, @designer.role_id, @d1.level_id)
        end
        closed = cycle(@framework)
        cycles.enroll(closed, @carol.id)
        cycles.close_cycle(closed)
        @open_cycles = [ cycle(@framework), cycle(@other) ]
        @open_cycles.each { |id| [ @carol, @dan, @erin ].each { |person| cycles.enroll(id, person.id) } }
        Person.where(id: [ @carol.id, @dan.id ]).update_all(status: "inactive")
      end
    end

    should "withdraw and unassign them, then find nothing more to do" do
      assert_equal({ withdraw: 2, unassign: 2 }, sweep)
      assert_empty sweep
      as_tenant do
        assert_equal %w[withdrawn withdrawn], AssessmentCycleEnrollment.where(person_id: @carol.id, cycle_id: @open_cycles).pluck(:status)
        assert_not PersonFrameworkAssignment.exists?(person_id: @carol.id)
      end
    end

    should "withdraw and unassign one forgotten before the sweep reached them" do
      as_tenant { @carol.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }

      assert_equal({ withdraw: 2, unassign: 2 }, sweep)
      as_tenant do
        assert_equal %w[withdrawn withdrawn], AssessmentCycleEnrollment.where(person_id: @carol.id, cycle_id: @open_cycles).pluck(:status)
        assert_not PersonFrameworkAssignment.exists?(person_id: @carol.id)
      end
    end

    should "write the events pinned from the sync's offboarding" do
      by_sweep = written { OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant.reload, correlation_id: "sync-run") }

      pinned = JSON.parse(PINNED_EVENTS.read)
      swept = labelled(by_sweep)

      assert_equal pinned.map(&:first).tally.select { _2 > 1 }, {}, "each stream appears once in the pin"
      assert_equal swept.map(&:first).tally.select { _2 > 1 }, {}, "each stream appears once in the sweep's events"
      assert_equal pinned.to_h, swept.to_h, "each stream's events, in the order that stream holds them"
    end

    should "leave someone the HRIS holds to the feed" do
      untouched = %w[enrolled] * 2
      sweep

      as_tenant do
        assert_equal untouched, AssessmentCycleEnrollment.where(person_id: @dan.id, cycle_id: @open_cycles).pluck(:status)
        assert_equal 2, PersonFrameworkAssignment.where(person_id: @dan.id).count
      end
    end

    should "leave someone Espalia holds who is still active" do
      sweep

      as_tenant do
        assert_equal %w[enrolled] * 2, AssessmentCycleEnrollment.where(person_id: @erin.id, cycle_id: @open_cycles).pluck(:status)
        assert_equal 2, PersonFrameworkAssignment.where(person_id: @erin.id).count
      end
    end

    should "withdraw them only once the tenant is fed" do
      @tenant.update!(person_development_fed_at: nil)

      assert_empty sweep
      assert as_tenant { PersonFrameworkAssignment.exists?(person_id: @carol.id) }
    end

    should "skip them while the enrollments rebuild, then withdraw them" do
      skipped = while_rebuilding(@tenant, AssessmentCycles::Projections::CurrentState) { sweep }

      assert_equal({ skipped_while_rebuilding: 4 }, skipped, "both loops wait: Ada and Dan for the HRIS, Erin for the manager, Carol for Espalia")
      replay(@tenant, AssessmentCycles::Projections::CurrentState)
      assert_equal({ withdraw: 2, unassign: 2 }, sweep)
    end
  end

  private

  def development = PersonDevelopment::CommandHandler.new

  def cycles = AssessmentCycles::CommandHandler.new

  def cycle(framework)
    SecureRandom.uuid_v7.tap { cycles.define_cycle(it, framework.framework_id, "Q1", "regular", 1) }
  end

  # Each stream the block writes to, with its events as readers see them, in
  # order. A causation id names the event before it, so it differs each run.
  def written
    store = Rails.configuration.event_store
    last = store.read.backward.limit(1).first
    written = nil
    ActiveRecord::Base.transaction(requires_new: true) do
      as_tenant { yield }
      events = (last ? store.read.from(last.event_id) : store.read).to_a
      written = events.group_by { store.streams_of(it.event_id).map(&:name).sort }.transform_values do |in_stream|
        in_stream.map { [ it.event_type, it.data, it.metadata.to_h.except(:timestamp, :valid_at, :causation_id) ] }
      end
      raise ActiveRecord::Rollback
    end
    written
  end

  # The written events as JSON, each id this test made replaced by its name.
  def labelled(written)
    names = { @tenant.id => "tenant", @carol.id => "carol", @framework.framework_id => "framework", @other.framework_id => "other",
              @open_cycles.first => "cycle", @open_cycles.last => "other_cycle", @e5.role_id => "engineer", @e5.level_id => "e5",
              @designer.role_id => "designer", @d1.level_id => "d1" }
    pattern = Regexp.union(names.keys)
    JSON.parse(JSON.generate(written.to_a)).to_json.gsub(pattern, names).then { JSON.parse(it) }
  end

  def sweep = OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant.reload)

  def held = as_tenant { PersonDevelopment::CommandHandler.new.load(@ada.id, @framework.framework_id) }

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
