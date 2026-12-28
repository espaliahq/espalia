# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class OrgGraph::PersonDevelopmentFeedTest < ActiveSupport::TestCase
  include RebuildLock
  include ActiveJob::TestHelper

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @development = PersonDevelopment::CommandHandler.new

    as_tenant do
      @framework = create(:framework_state)
      @e_role = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: @e_role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      @e6 = create(:framework_level, role_id: @e_role.role_id, ordinal: 6, code: "E6", title: "Lead SWE")
      @lead = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-lead")
      @ada = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada")
      @people.record_person(@lead.id, **HIBOB, employment_status: "employed")
      @people.record_person(@ada.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5",
                                     manager_id: @lead.id)
    end
  end

  should "assign and record the manager, then find nothing more to do" do
    assert_equal %i[assign record_manager], reconcile(@ada)
    assert_empty reconcile(@ada)

    held = held(@ada)
    assert_equal [ @e_role.role_id, @e5.level_id, @lead.id ], [ held.role_id, held.level_id, held.manager_id ]
  end

  should "report what it would do without doing it" do
    assert_equal %i[assign record_manager], reconcile(@ada, apply: false)
    assert_not held(@ada).assigned?
  end

  should "change the level alone when only the level moved" do
    reconcile(@ada)
    as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }

    assert_equal %i[change_level], reconcile(@ada)
    assert_equal @e6.level_id, held(@ada).level_id
  end

  should "apply a level synced on the tenant's today while UTC is still on the day before" do
    reconcile(@ada)
    local_today = Date.current + 3
    @tenant.update!(time_zone: "Pacific/Auckland")

    travel_to(Time.utc(local_today.year, local_today.month, local_today.day) - 11.hours) do
      as_tenant { @people.change_level(@ada.id, "6", provider: "hibob", effective_on: local_today) }

      assert_equal %i[change_level], reconcile(@ada)
    end
  end

  should "not apply a level dated after the tenant's today though UTC has reached it" do
    reconcile(@ada)
    local_today = Date.current + 3
    @tenant.update!(time_zone: "Pacific/Honolulu")

    travel_to(Time.utc(local_today.year, local_today.month, local_today.day) + 32.hours) do
      as_tenant { @people.change_level(@ada.id, "6", provider: "hibob", effective_on: local_today + 1) }

      assert_empty reconcile(@ada)
    end
  end

  should "read the level label as a decimal number" do
    as_tenant do
      create(:framework_level, role_id: @e_role.role_id, ordinal: 8, code: "E8", title: "Principal SWE")
      create(:framework_level, role_id: @e_role.role_id, ordinal: 10, code: "E10", title: "Distinguished SWE")
    end
    reconcile(@ada)

    codes = %w[08 010 8].map do |label|
      as_tenant { @people.change_level(@ada.id, label, **HIBOB) }
      reconcile(@ada)
      as_tenant { FrameworkState::Level.find_by!(level_id: held(@ada).level_id).code }
    end

    assert_equal %w[E8 E10 E8], codes
  end

  should "keep the level when the new label isn't a number" do
    reconcile(@ada)
    as_tenant { @people.change_level(@ada.id, "Senior", **HIBOB) }

    assert_empty reconcile(@ada)
    assert_equal @e5.level_id, held(@ada).level_id
  end

  should "keep the assignment when the new title maps to nothing" do
    reconcile(@ada)
    as_tenant { @people.change_title(@ada.id, "Chef", **HIBOB) }

    assert_empty reconcile(@ada)
    assert_equal @e5.level_id, held(@ada).level_id
  end

  should "reassign someone who returns, keeping the manager on record" do
    reconcile(@ada)
    as_tenant { @people.leave(@ada.id, provider: "hibob", effective_on: "2026-06-30") }
    assert_equal %i[unassign], reconcile(@ada)

    as_tenant { @people.return_to_work(@ada.id, provider: "hibob", effective_on: "2026-09-01") }
    assert_equal %i[assign], reconcile(@ada)
    assert_equal @lead.id, held(@ada).manager_id
  end

  should "offboard a leaver from every framework and every open cycle" do
    reconcile(@ada)
    as_tenant do
      other = create(:framework_state)
      other_role = create(:framework_role, code: "D", name: "Designer")
      other_level = create(:framework_level, role_id: other_role.role_id, ordinal: 1, code: "D1", title: "Designer")
      @development.assign_to_framework(@ada.id, other.framework_id, other_role.role_id, other_level.level_id)
      cycles = AssessmentCycles::CommandHandler.new
      [ @framework, other ].each do |framework|
        cycle_id = SecureRandom.uuid_v7
        cycles.define_cycle(cycle_id, framework.framework_id, "Q1", "regular", 1)
        cycles.enroll(cycle_id, @ada.id)
      end
      @people.leave(@ada.id, provider: "hibob", effective_on: "2026-06-30")
    end

    assert_equal %i[withdraw withdraw unassign unassign], reconcile(@ada)
    as_tenant do
      assert_not PersonFrameworkAssignment.exists?(person_id: @ada.id)
      assert_not AssessmentCycleEnrollment.active.exists?(person_id: @ada.id)
    end
  end

  should "enroll a returner again only in the open cycle of the framework they return to" do
    reconcile(@ada)
    as_tenant do
      other = create(:framework_state)
      other_role = create(:framework_role, code: "D", name: "Designer")
      other_level = create(:framework_level, role_id: other_role.role_id, ordinal: 1, code: "D1", title: "Designer")
      @development.assign_to_framework(@ada.id, other.framework_id, other_role.role_id, other_level.level_id)
      cycles = AssessmentCycles::CommandHandler.new
      @returned_to, @not_returned_to = [ @framework, other ].map do |framework|
        SecureRandom.uuid_v7.tap do |cycle_id|
          cycles.define_cycle(cycle_id, framework.framework_id, "Q1", "regular", 1)
          cycles.enroll(cycle_id, @ada.id)
        end
      end
      @people.leave(@ada.id, provider: "hibob", effective_on: "2026-06-30")
    end
    assert_equal %i[withdraw withdraw unassign unassign], reconcile(@ada)

    as_tenant { @people.return_to_work(@ada.id, provider: "hibob", effective_on: "2026-09-01") }
    assert_equal %i[assign], reconcile(@ada)
    as_tenant do
      assert_equal [ @returned_to ], AssessmentCycleEnrollment.active.where(person_id: @ada.id).pluck(:cycle_id)
      assert AssessmentCycleEnrollment.withdrawn.exists?(person_id: @ada.id, cycle_id: @not_returned_to)
    end
  end

  should "clear a manager only when the HRIS recorded none" do
    reconcile(@ada)
    as_tenant { @people.change_manager(@ada.id, nil, **HIBOB) }

    assert_equal %i[clear_manager], reconcile(@ada)
    assert_nil held(@ada).manager_id
  end

  should "keep a manager no provider has supplied" do
    as_tenant do
      @people.record_person(grace = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-grace").id, **HIBOB,
                            employment_status: "employed", title: "Software Engineer", level: "5")
      @development.assign_to_framework(grace, @framework.framework_id, @e_role.role_id, @e5.level_id)
      @development.record_reporting_manager(grace, @framework.framework_id, @lead.id)

      assert_empty OrgGraph::PersonDevelopmentFeed.new(@tenant).reconcile(grace)
      assert_equal @lead.id, @development.load(grace, @framework.framework_id).manager_id
    end
  end

  should "record the manager in every framework the person is assigned in, placing them only in the mapped one" do
    reconcile(@ada)
    other = as_tenant do
      create(:framework_state).tap do |framework|
        role = create(:framework_role, code: "D", name: "Designer")
        level = create(:framework_level, role_id: role.role_id, ordinal: 1, code: "D1", title: "Designer")
        @development.assign_to_framework(@ada.id, framework.framework_id, role.role_id, level.level_id)
        @other_level = level.level_id
      end
    end
    as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }

    assert_equal %i[change_level record_manager], reconcile(@ada)
    assert_equal [ @e6.level_id, @lead.id ], [ held(@ada).level_id, held(@ada).manager_id ]
    in_other = as_tenant { @development.load(@ada.id, other.framework_id) }
    assert_equal [ @other_level, @lead.id ], [ in_other.level_id, in_other.manager_id ]
    assert_empty reconcile(@ada)
  end

  context "for someone Espalia holds" do
    setup do
      as_tenant do
        @carol = create(:person, tenant: @tenant, hris_source: nil)
        @people.record_person(@carol.id, provider: "espalia", effective_on: "2026-02-01", employment_status: "employed",
                                         title: "Software Engineer", level: "5", manager_id: @lead.id)
        @development.assign_to_framework(@carol.id, @framework.framework_id, @e_role.role_id, @e5.level_id)
      end
    end

    should "record and clear the manager, and never place or offboard them" do
      assert_equal %i[record_manager], reconcile(@carol)
      assert_equal "org_graph", as_tenant { RecordedReportingManager.find_by!(person_id: @carol.id).source }
      as_tenant { @people.change_level(@carol.id, "6", provider: "espalia", effective_on: "2026-03-01") }
      assert_empty reconcile(@carol)
      as_tenant { @people.change_manager(@carol.id, nil, provider: "espalia", effective_on: "2026-03-01") }
      assert_equal %i[clear_manager], reconcile(@carol)

      assert_equal [ @e5.level_id, nil ], [ held(@carol).level_id, held(@carol).manager_id ]
      assert as_tenant { PersonFrameworkAssignment.exists?(person_id: @carol.id) }
    end

    should "leave someone unassigned with nothing" do
      as_tenant { @development.offboard_from_framework(@carol.id, @framework.framework_id) }

      assert_empty reconcile(@carol)
      assert_not held(@carol).assigned?
    end

    should "keep the manager on record once they leave" do
      reconcile(@carol)
      as_tenant { @people.leave(@carol.id, provider: "espalia", effective_on: "2026-06-30") }

      assert_empty reconcile(@carol)
      assert_equal @lead.id, held(@carol).manager_id
      assert as_tenant { PersonFrameworkAssignment.exists?(person_id: @carol.id) }
    end

    should "record the manager Espalia changes as it happens, once the tenant is fed" do
      @tenant.update!(person_development_fed_at: Time.current)
      counts = OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
        as_tenant { @people.change_manager(@carol.id, @ada.id, provider: "espalia", effective_on: "2026-03-01") }
      end

      assert_equal({ record_manager: 1 }, counts)
      assert_equal @ada.id, held(@carol).manager_id
    end

    should "give someone forgotten nothing" do
      as_tenant { @carol.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }

      assert_empty reconcile(@carol)
      assert_nil held(@carol).manager_id
    end
  end

  should "withdraw and unassign a leaver the Org Graph has since forgotten, then find nothing more to do" do
    reconcile(@ada)
    as_tenant do
      cycles = AssessmentCycles::CommandHandler.new
      cycles.define_cycle(cycle_id = SecureRandom.uuid_v7, @framework.framework_id, "Q1", "regular", 1)
      cycles.enroll(cycle_id, @ada.id)
      @people.leave(@ada.id, provider: "hibob", effective_on: "2026-06-30")
      @people.forget_person(@ada.id, effective_on: "2026-07-01", reason: "request", requested_by_id: @lead.id)
      @ada.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, forgotten_at: Time.current)
    end

    assert_equal %i[withdraw unassign], reconcile(@ada)
    assert_empty reconcile(@ada)
    assert_not held(@ada).assigned?
    as_tenant { assert_not AssessmentCycleEnrollment.active.exists?(person_id: @ada.id) }
  end

  should "refuse while the assignments it plans from are rebuilt" do
    while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) do
      assert_raises(ProjectionVersion::Rebuilding) { reconcile(@ada) }
    end
    assert_not held(@ada).assigned?
  end

  context "the handler" do
    setup { @tenant.update!(person_development_fed_at: Time.current) }

    should "reconcile on an Org Graph change and count it" do
      counts = OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
        as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }
      end

      assert_equal({ assign: 1, record_manager: 1 }, counts)
      assert_equal @e6.level_id, held(@ada).level_id
    end

    should "count a refusal without failing the Org Graph write" do
      refusing = Object.new.tap { |feed| feed.define_singleton_method(:reconcile) { |_| raise "refused" } }
      counts = OrgGraph::PersonDevelopmentFeed.stub(:new, refusing) do
        OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
          as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }
        end
      end

      assert_equal({ errors: 1 }, counts)
      as_tenant { assert_equal "6", OrgGraph::Repository.new.load_person(@ada.id).fact(:level) }
    end

    should "count an event whose tenant cannot be found" do
      event = OrgGraph::Events::LevelChanged.new(data: { person_id: SecureRandom.uuid },
                                                 metadata: { tenant_id: SecureRandom.uuid })

      counts = OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
        OrgGraph::SyncHandlers::PersonDevelopmentFeed.new.call(event)
      end

      assert_equal({ errors: 1 }, counts)
    end

    should "bring a manager change made during a rebuild to the stream once the rebuild ends" do
      reconcile(@ada)
      bea = as_tenant { create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-bea") }
      as_tenant { @people.record_person(bea.id, **HIBOB, employment_status: "employed") }

      counts = while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) do
        OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
          as_tenant { @people.change_manager(@ada.id, bea.id, provider: "hibob", effective_on: "2026-03-01") }
        end.tap do
          assert_enqueued_jobs(1, only: OrgGraph::PersonDevelopmentReconcileJob) { perform_enqueued_jobs }
        end
      end
      assert_equal({ retried: 1 }, counts)
      assert_equal @lead.id, held(@ada).manager_id

      replay(@tenant, PersonDevelopment::Projections::CurrentAssessment)
      perform_enqueued_jobs

      assert_equal bea.id, held(@ada).manager_id
      assert_no_enqueued_jobs
    end

    should "report a reconcile it could not queue during a rebuild, without failing the Org Graph write" do
      refuse = ->(*) { raise ActiveJob::EnqueueError, "the queue is down" }

      reports = capture_error_reports(ActiveJob::EnqueueError) do
        OrgGraph::PersonDevelopmentReconcileJob.queue_adapter.stub(:enqueue, refuse) do
          while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) do
            as_tenant { @people.change_level(@ada.id, "6", **HIBOB) }
          end
        end
      end

      assert_equal [ "the queue is down" ], reports.map { it.error.message }
      as_tenant { assert_equal "6", OrgGraph::Repository.new.load_person(@ada.id).fact(:level) }
    end

    should "report a reconcile still refused after its last try, and enqueue no more" do
      job = OrgGraph::PersonDevelopmentReconcileJob.new(@tenant, @ada.id)
      job.exception_executions = { "[ProjectionVersion::Rebuilding]" => OrgGraph::PersonDevelopmentReconcileJob::RETRY_ATTEMPTS - 1 }
      reported = []
      subscriber = Object.new.tap { |s| s.define_singleton_method(:report) { |error, **| reported << error } }
      Rails.error.subscribe(subscriber)

      while_rebuilding(@tenant, PersonDevelopment::Projections::CurrentAssessment) { job.perform_now }

      assert_equal [ ProjectionVersion::Rebuilding ], reported.map(&:class)
      assert_no_enqueued_jobs
    ensure
      Rails.error.unsubscribe(subscriber)
    end
  end

  private

  def reconcile(person, apply: true)
    as_tenant { OrgGraph::PersonDevelopmentFeed.new(@tenant, apply:).reconcile(person.id) }
  end

  def held(person)
    as_tenant { @development.load(person.id, @framework.framework_id) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
