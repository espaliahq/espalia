# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"
require_relative "../../support/advisory_lock_spy"
require_relative "../../support/no_side_effects"

class OrgGraph::PersonDevelopmentCutoverTest < ActiveSupport::TestCase
  include RebuildLock
  include AdvisoryLockSpy
  include NoSideEffects

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
    @tenant.claim_hris_facts!
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @framework = create(:framework_state)
      role = create(:framework_role, code: "E", name: "Software Engineer")
      level = create(:framework_level, role_id: role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      @e6 = create(:framework_level, role_id: role.role_id, ordinal: 6, code: "E6", title: "Lead SWE")
      @lead = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-lead")
      @ada = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada")
      @people.record_person(@lead.id, **HIBOB, employment_status: "employed")
      @people.record_person(@ada.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5",
                                     manager_id: @lead.id)
      development = PersonDevelopment::CommandHandler.new
      development.assign_to_framework(@ada.id, @framework.framework_id, role.role_id, level.level_id)
      development.record_reporting_manager(@ada.id, @framework.framework_id, @lead.id)
    end
    @cutover = OrgGraph::PersonDevelopmentCutover.new(@tenant)
  end

  should "feed a tenant whose streams already agree" do
    assert_empty @cutover.run(apply: false).changes
    assert_not @tenant.reload.person_development_fed?

    assert @cutover.run(apply: true).applied
    assert @tenant.reload.person_development_fed?
  end

  should "refuse while a sync runs before it waits for the tenant's row" do
    key = OrgGraph::PeopleCutover.lock_key(@tenant)
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    syncing = PG.connect(**config.slice(:host, :port, :password).compact, user: config[:username], dbname: config[:database])
    syncing.exec_params("SELECT pg_advisory_lock_shared($1)", [ key ])

    taken = locks_taken { assert_raises(OrgGraph::PeopleCutover::SyncRunning) { @cutover.run(apply: true) } }

    assert_equal [ [ :try_key, key ] ], taken
  ensure
    syncing&.exec_params("SELECT pg_advisory_unlock_shared($1)", [ key ])
    syncing&.close
  end

  should "refuse a tenant whose people are not cut over, or that is already fed" do
    @tenant.update!(org_graph_people_projected_at: nil)
    assert_raises(OrgGraph::PersonDevelopmentCutover::PeopleNotCutOver) { @cutover.run(apply: false) }

    @tenant.update!(org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    assert_raises(OrgGraph::PersonDevelopmentCutover::AlreadyFed) { @cutover.run(apply: false) }
  end

  should "try its key, then hold the structure's lock, then the tenant's row, when it applies" do
    taken = locks_taken { @cutover.run(apply: true) }

    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ], [ structure_stream, false ],
                   [ :tenant_row, "NO KEY UPDATE" ] ], taken.first(3)
  end

  should "leave the structure's lock alone on a dry run" do
    taken = locks_taken { @cutover.run(apply: false) }

    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ], [ :tenant_row, "NO KEY UPDATE" ] ], taken.first(2)
    assert_not_includes taken.map(&:first), structure_stream
  end

  should "say a tenant is already fed, rather than that a sync is running" do
    @tenant.update!(person_development_fed_at: Time.current)
    @cutover.define_singleton_method(:exclusive_lock) { false }

    assert_raises(OrgGraph::PersonDevelopmentCutover::AlreadyFed) { @cutover.run(apply: true) }
  end

  should "refuse while a projection the feed reads is rebuilt" do
    while_rebuilding(@tenant, AssessmentCycles::Projections::CurrentState) do
      assert_raises(ProjectionVersion::Rebuilding) { @cutover.run(apply: true) }
    end
    assert_not @tenant.reload.person_development_fed?
  end

  should "refuse when the Org Graph disagrees beyond a manager clear" do
    as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }

    report = @cutover.run(apply: true)

    assert_equal({ change_level: [ @ada.id ] }, report.changes)
    assert_match "change_level", report.refusal
    assert_not @tenant.reload.person_development_fed?
  end

  context "with a manager the HRIS no longer names" do
    setup { as_tenant { @people.change_manager(@ada.id, nil, **HIBOB) } }

    should "read one person for the console without issuing anything or keeping any write" do
      events = Rails.configuration.event_store.read.count

      assert_nil assert_no_side_effects { @cutover.failure_for(@ada.id) }

      assert_equal events, Rails.configuration.event_store.read.count
      assert_equal({ clear_manager: [ @ada.id ] }, @cutover.run(apply: false).changes)
    end

    should "list the clear and keep nothing until the operator confirms it" do
      report = @cutover.run(apply: true)

      assert_equal({ clear_manager: [ @ada.id ] }, report.changes)
      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
      assert_equal @lead.id, manager_of(@ada)
    end

    should "clear it once the dry run's confirmation is given" do
      confirmation = @cutover.run(apply: false).confirmation

      assert @cutover.run(apply: true, confirmation:).applied
      assert @tenant.reload.person_development_fed?
      assert_nil manager_of(@ada)
    end

    should "refuse when a different person's clear takes the place of the one confirmed" do
      bea = as_tenant do
        person = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-bea")
        @people.record_person(person.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5",
                                         manager_id: @lead.id)
        development = PersonDevelopment::CommandHandler.new
        development.assign_to_framework(person.id, @framework.framework_id, role_id_of(@ada), level_id_of(@ada))
        development.record_reporting_manager(person.id, @framework.framework_id, @lead.id)
        person
      end
      confirmation = @cutover.run(apply: false).confirmation
      as_tenant do
        @people.change_manager(@ada.id, @lead.id, **HIBOB)
        @people.change_manager(bea.id, nil, **HIBOB)
      end

      report = @cutover.run(apply: true, confirmation:)

      assert_equal({ clear_manager: [ bea.id ] }, report.changes)
      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
    end
  end

  context "with leavers still assigned and enrolled" do
    setup do
      as_tenant do
        @cycle_id = SecureRandom.uuid_v7
        AssessmentCycles::CommandHandler.new.define_cycle(@cycle_id, @framework.framework_id, "Q1", "regular", 1)
        @cy, @dee = %w[hb-cy hb-dee].map do |external_id|
          person = create(:person, tenant: @tenant, hris_source: "hibob", external_id:)
          @people.record_person(person.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5")
          PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, @framework.framework_id, role_id_of(@ada), level_id_of(@ada))
          @people.leave(person.id, provider: "hibob", effective_on: "2026-06-30")
          person
        end
        @people.forget_person(@dee.id, effective_on: "2026-07-01", reason: "request", requested_by_id: @lead.id)
        @dee.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, forgotten_at: Time.current)
      end
    end

    should "list their offboarding, apply it once confirmed, and end fed with neither taking part" do
      leavers = [ @cy.id, @dee.id ].sort
      as_tenant { assert_equal leavers, AssessmentCycleEnrollment.active.where(cycle_id: @cycle_id, person_id: leavers).pluck(:person_id).sort }
      report = @cutover.run(apply: false)
      assert_equal({ leaver_withdraw: leavers, leaver_unassign: leavers }, report.changes)

      assert_match "not the ones confirmed", @cutover.run(apply: true).refusal
      assert_not @tenant.reload.person_development_fed?

      assert @cutover.run(apply: true, confirmation: report.confirmation).applied
      assert @tenant.reload.person_development_fed?
      as_tenant do
        assert_not PersonFrameworkAssignment.exists?(person_id: leavers)
        assert_not AssessmentCycleEnrollment.active.exists?(person_id: leavers)
      end
    end

    should "refuse when a leaver returns after the dry run" do
      confirmation = @cutover.run(apply: false).confirmation
      as_tenant { @people.return_to_work(@cy.id, provider: "hibob", effective_on: "2026-09-01") }

      report = @cutover.run(apply: true, confirmation:)

      assert_equal({ leaver_withdraw: [ @dee.id ], leaver_unassign: [ @dee.id ] }, report.changes.slice(*OrgGraph::PersonDevelopmentCutover::EXPECTED))
      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
      as_tenant { assert PersonFrameworkAssignment.exists?(person_id: @cy.id) }
    end
  end

  should "hand the console the error a person could not be read with, message and all" do
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false)
    def feed.reconcile(_person_id) = raise(KeyError, "missing level")

    failure = OrgGraph::PersonDevelopmentFeed.stub(:new, feed) { assert_no_side_effects { @cutover.failure_for(@ada.id) } }

    assert_instance_of KeyError, failure
    assert_equal "missing level", failure.message
  end

  should "hand the console the error that stopped a leaver's stream loading after their reconcile" do
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false)
    def feed.reconcile(_person_id) = %i[withdraw]
    repository = Object.new
    def repository.load_person(_person_id) = raise(KeyError, "stream unreadable")

    failure = OrgGraph::PersonDevelopmentFeed.stub(:new, feed) do
      OrgGraph::Repository.stub(:new, repository) { assert_no_side_effects { @cutover.failure_for(@ada.id) } }
    end

    assert_instance_of KeyError, failure
    assert_equal "stream unreadable", failure.message
  end

  should "read the next person after a database error loading one leaver's stream, and name that error to the console" do
    failing_id, other_id = [ @lead.id, @ada.id ].sort
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false)
    def feed.reconcile(_person_id) = %i[withdraw]
    repository = Object.new
    repository.define_singleton_method(:load_person) do |person_id|
      ActiveRecord::Base.connection.execute("SELECT 1/0") if person_id == failing_id
      Struct.new(:left?).new(true)
    end

    report, failure = OrgGraph::PersonDevelopmentFeed.stub(:new, feed) do
      OrgGraph::Repository.stub(:new, repository) { [ @cutover.run(apply: false), @cutover.failure_for(failing_id) ] }
    end

    assert_equal({ failing_id => "ActiveRecord::StatementInvalid" }, report.failed)
    assert_equal [ other_id ], report.changes.values.flatten.uniq
    assert_instance_of ActiveRecord::StatementInvalid, failure
    assert_match(/division by zero/, failure.message)
  end

  should "refuse a console lookup while a projection the feed reads is rebuilt" do
    while_rebuilding(@tenant, AssessmentCycles::Projections::CurrentState) do
      assert_raises(ProjectionVersion::Rebuilding) { @cutover.failure_for(@ada.id) }
    end
  end

  should "refuse a withdrawal or unassignment for someone who has not left" do
    ada_id = @ada.id
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false)
    feed.define_singleton_method(:reconcile) { |person_id| person_id == ada_id ? %i[unassign] : [] }

    report = OrgGraph::PersonDevelopmentFeed.stub(:new, feed) { @cutover.run(apply: true) }

    assert_equal({ unassign: [ @ada.id ] }, report.changes)
    assert_match "disagrees with Person Development: unassign", report.refusal
    assert_not @tenant.reload.person_development_fed?
  end

  context "when Person Development has drifted since the last sync" do
    should "refuse a level the mapping now gives, naming ACCEPT_FEED, and make it once accepted" do
      as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }

      assert_match "ACCEPT_FEED=1", @cutover.run(apply: true).refusal
      accept_and_apply(change_level: [ @ada.id ])

      assert_equal @e6.level_id, level_id_of(@ada)
    end

    should "refuse an assignment for a title newly mapped, and make it once accepted" do
      bea = hired { |person| @people.record_person(person.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5") }

      assert_match "ACCEPT_FEED=1", @cutover.run(apply: true).refusal
      accept_and_apply(assign: [ bea.id ])

      assert_equal level_id_of(@ada), level_id_of(bea)
    end

    should "refuse to record a manager Person Development never recorded, and record it once accepted" do
      bea = hired do |person|
        @people.record_person(person.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5", manager_id: @lead.id)
        PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, @framework.framework_id, role_id_of(@ada), level_id_of(@ada))
      end

      assert_match "ACCEPT_FEED=1", @cutover.run(apply: true).refusal
      accept_and_apply(record_manager: [ bea.id ])

      assert_equal @lead.id, manager_of(bea)
    end

    should "list a stale manager in a second framework as acceptable, and record it once accepted" do
      other = as_tenant do
        create(:framework_state).tap do |framework|
          role = create(:framework_role, code: "D", name: "Designer")
          level = create(:framework_level, role_id: role.role_id, ordinal: 1, code: "D1", title: "Designer")
          development = PersonDevelopment::CommandHandler.new
          development.assign_to_framework(@ada.id, framework.framework_id, role.role_id, level.level_id)
          development.record_reporting_manager(@ada.id, framework.framework_id, create(:person, tenant: @tenant).id)
        end
      end

      report = @cutover.run(apply: true)
      assert_equal({ record_manager: [ @ada.id ] }, report.changes)
      assert_match "ACCEPT_FEED=1", report.refusal
      accept_and_apply(record_manager: [ @ada.id ])

      assert_equal @lead.id, as_tenant { PersonDevelopment::CommandHandler.new.load(@ada.id, other.framework_id).manager_id }
    end

    should "refuse a confirmation from a dry run that did not accept the feed" do
      as_tenant { @people.change_manager(@ada.id, nil, **HIBOB) }
      confirmation = @cutover.run(apply: false).confirmation

      report = @cutover.run(apply: true, confirmation:, accept_feed: true)

      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
    end

    should "refuse a level the mapping changes between the dry run and the apply" do
      as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }
      confirmation = @cutover.run(apply: false, accept_feed: true).confirmation
      as_tenant do
        create(:framework_level, role_id: role_id_of(@ada), ordinal: 7, code: "E7", title: "Principal SWE")
        @people.change_level(@ada.id, "7", **HIBOB)
      end

      report = @cutover.run(apply: true, confirmation:, accept_feed: true)

      assert_equal({ change_level: [ @ada.id ] }, report.changes)
      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
    end

    should "refuse a manager the HRIS changes between the dry run and the apply" do
      bea = hired do |person|
        @people.record_person(person.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5", manager_id: @lead.id)
        PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, @framework.framework_id, role_id_of(@ada), level_id_of(@ada))
      end
      confirmation = @cutover.run(apply: false, accept_feed: true).confirmation
      as_tenant { @people.change_manager(bea.id, @ada.id, **HIBOB) }

      report = @cutover.run(apply: true, confirmation:, accept_feed: true)

      assert_equal({ record_manager: [ bea.id ] }, report.changes)
      assert_match "not the ones confirmed", report.refusal
      assert_not @tenant.reload.person_development_fed?
    end

    should "roll back when the mapping changes after the preview, inside the apply" do
      as_tenant do
        @people.change_level(@ada.id, "6", **HIBOB)
        create(:framework_level, role_id: role_id_of(@ada), ordinal: 7, code: "E7", title: "Principal SWE")
      end
      before = level_id_of(@ada)
      confirmation = @cutover.run(apply: false, accept_feed: true).confirmation
      tenant = @cutover.instance_variable_get(:@tenant)
      feed = @cutover.method(:feed!)
      @cutover.define_singleton_method(:feed!) do |report|
        tenant.hris_config.map_title("Software Engineer", framework_role_code: "E", level_ordinal: 7)
        tenant.save!
        feed.call(report)
      end

      error = assert_raises(OrgGraph::PersonDevelopmentCutover::ChangedSinceDryRun) { @cutover.run(apply: true, confirmation:, accept_feed: true) }

      assert_match "#{@ada.id} changed since the dry run", error.message
      assert_not @tenant.reload.person_development_fed?
      assert_equal before, level_id_of(@ada)
    end

    should "roll back when a confirmed change resolves to nothing inside the apply" do
      as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }
      before = level_id_of(@ada)
      confirmation = @cutover.run(apply: false, accept_feed: true).confirmation
      role = as_tenant { FrameworkState::Role.find_by!(role_id: role_id_of(@ada)) }
      feed = @cutover.method(:feed!)
      @cutover.define_singleton_method(:feed!) do |report|
        role.update!(code: "SWE")
        feed.call(report)
      end

      error = assert_raises(OrgGraph::PersonDevelopmentCutover::ChangedSinceDryRun) { @cutover.run(apply: true, confirmation:, accept_feed: true) }

      assert_match "#{@ada.id} changed since the dry run", error.message
      assert_not @tenant.reload.person_development_fed?
      assert_equal before, level_id_of(@ada)
    end

    should "refuse a withdrawal or unassignment for someone who has not left, even when accepted" do
      ada_id = @ada.id
      feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false)
      feed.define_singleton_method(:reconcile) { |person_id| person_id == ada_id ? %i[unassign] : [] }

      report = OrgGraph::PersonDevelopmentFeed.stub(:new, feed) do
        @cutover.run(apply: true, confirmation: @cutover.run(apply: false, accept_feed: true).confirmation, accept_feed: true)
      end

      assert_equal({ unassign: [ @ada.id ] }, report.changes)
      assert_match "disagrees with Person Development: unassign", report.refusal
      assert_no_match "ACCEPT_FEED", report.refusal
      assert_not @tenant.reload.person_development_fed?
    end
  end

  should "digest only the expected changes' person ids when not accepting the feed" do
    report = OrgGraph::PersonDevelopmentCutover::Report.new(
      changes: { leaver_withdraw: %w[p-2 p-1], leaver_unassign: %w[p-2], clear_manager: %w[p-3] },
      failed: {}, refusal: nil, applied: false,
      targets: { "p-4" => [ [ :change_level, { framework_id: "f-1", level_id: "l-1" } ] ] }
    )

    assert_equal "78d1f21f8e4d", report.confirmation
  end

  private

  def structure_stream = as_tenant { EventStreamNaming.org_structure_stream }

  def accept_and_apply(changes)
    assert_not @tenant.reload.person_development_fed?
    report = @cutover.run(apply: false, accept_feed: true)
    assert_equal changes, report.changes

    assert @cutover.run(apply: true, confirmation: report.confirmation, accept_feed: true).applied
    assert @tenant.reload.person_development_fed?
  end

  def hired
    as_tenant do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-bea").tap { yield it }
    end
  end

  def role_id_of(person) = held(person).role_id

  def level_id_of(person) = held(person).level_id

  def held(person) = as_tenant { PersonDevelopment::CommandHandler.new.load(person.id, @framework.framework_id) }

  def manager_of(person)
    as_tenant { PersonDevelopment::CommandHandler.new.load(person.id, @framework.framework_id).manager_id }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
