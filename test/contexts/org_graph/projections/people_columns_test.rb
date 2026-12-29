# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/projection_replay"
require_relative "../../../support/advisory_lock_spy"

class OrgGraph::Projections::PeopleColumnsTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include AdvisoryLockSpy

  PROVENANCE = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant, job_title: "Engineer")
    end
  end

  context "a tenant the HRIS sync still writes" do
    should "leave the row as the sync wrote it" do
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "left", title: "Designer", manager_id: @grace.id)
      end

      assert_equal [ "Engineer", nil, "active" ], columns(@ada)
    end

    should "leave the rows alone on reset" do
      OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant)

      assert_equal [ "Engineer", nil, "active" ], columns(@ada)
    end

    should "refuse a fold that says the structure's lock is held when it isn't" do
      assert_raises(ArgumentError) { OrgGraph::Projections::PeopleColumns.fold!(tenant: @tenant, lock: :structure_held) }
    end
  end

  context "a tenant cut over to the Org Graph" do
    setup { @tenant.update!(org_graph_people_projected_at: Time.current) }

    should "write for a request whose tenant was loaded before the cut-over" do
      stale = Tenant.find(@tenant.id).tap { it.org_graph_people_projected_at = nil }

      ActsAsTenant.with_tenant(stale) { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer") }

      assert_equal "Designer", columns(@ada).first
    end

    should "write the title, manager and status a person was recorded with" do
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer", manager_id: @grace.id)
      end

      assert_equal [ "Designer", @grace.id, "active" ], columns(@ada)
    end

    should "count a hire who has not started as active" do
      as_tenant { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "pending") }

      assert_equal "active", columns(@ada).last
    end

    should "follow each change, clearing a title or a manager the provider drops" do
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer", manager_id: @grace.id)
        @handler.change_title(@ada.id, nil, **PROVENANCE)
        @handler.change_manager(@ada.id, nil, **PROVENANCE)
        @handler.leave(@ada.id, provider: "espalia", effective_on: "2026-03-01")
      end
      assert_equal [ nil, nil, "inactive" ], columns(@ada)

      as_tenant { @handler.return_to_work(@ada.id, provider: "espalia", effective_on: "2026-04-01") }
      assert_equal "active", columns(@ada).last
    end

    should "leave someone with no stream alone on reset, since no event would write them back" do
      as_tenant { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer") }
      as_tenant { Person.where(id: [ @ada.id, @grace.id ]).update_all(job_title: "Stale") }

      OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant)

      assert_equal [ @ada.id ], OrgGraph::Projections::PeopleColumns.recorded_person_ids(@tenant)
      assert_equal "Designer", columns(@ada).first
      assert_equal "Stale", columns(@grace).first
    end

    OrgGraph::Projections::PeopleColumns::LOCKS.each do |lock|
      should "fold each person to what resetting and replaying every event wrote, locking #{lock}" do
        as_tenant do
          @recorded_as_left, @returned, @corrected, @forgotten, @unrecorded = create_list(:person, 5, tenant: @tenant, job_title: "Engineer")
          @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer", manager_id: @grace.id)
          @handler.change_title(@ada.id, "Junior designer", provider: "espalia", effective_on: "2026-01-01")
          @handler.record_person(@grace.id, **PROVENANCE, employment_status: "employed", title: "Lead")
          @handler.record_person(@recorded_as_left.id, **PROVENANCE, employment_status: "left", title: "Analyst", manager_id: @grace.id)
          @handler.record_person(@returned.id, **PROVENANCE, employment_status: "employed")
          @handler.leave(@returned.id, provider: "espalia", effective_on: "2026-03-01")
          @handler.return_to_work(@returned.id, provider: "espalia", effective_on: "2026-04-01")
          @handler.sync_person(@corrected.id, **PROVENANCE, employment_status: "employed", title: "Tester")
          @handler.sync_person(@corrected.id, **PROVENANCE, effective_on: "2026-05-01", employment_status: "left", left_on: "2026-05-01")
          @handler.sync_person(@corrected.id, **PROVENANCE, effective_on: "2026-05-02", employment_status: "left", left_on: "2026-04-15")
          @handler.record_person(@forgotten.id, **PROVENANCE, employment_status: "employed", title: "Writer")
          @handler.leave(@forgotten.id, provider: "espalia", effective_on: "2026-03-01")
        end
        forget(@forgotten)
        live = people_rows
        assert_equal 2, stream(@corrected).count { it.is_a?(OrgGraph::Events::PersonLeft) }
        assert_predicate Person.unscoped.find(@forgotten.id), :forgotten?

        reset_and_replay_every_event
        replayed = people_rows
        as_tenant { Person.unscoped.where(tenant_id: @tenant.id).update_all(job_title: "Stale", manager_id: nil, status: "active") }
        fold(lock)

        assert_equal live, replayed
        assert_equal replayed.except(@unrecorded.id), people_rows.except(@unrecorded.id)
        assert_equal [ "Stale", nil, "active", nil ], people_rows.fetch(@unrecorded.id)
        assert_equal [ "Designer", @grace.id, "active" ], columns(@ada)
        assert_equal [ "Analyst", @grace.id, "inactive" ], columns(@recorded_as_left)
      end
    end

    should "read the reset tenant's streams while another tenant is current" do
      as_tenant { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "left", title: "Designer") }
      as_tenant { Person.where(id: @ada.id).update_all(job_title: "Stale", status: "active") }

      ActsAsTenant.with_tenant(create(:tenant)) { OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant) }

      assert_equal [ "Designer", nil, "inactive" ], columns(@ada)
    end

    should "share the structure's lock before each person's, one person at a time, on reset" do
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed")
        @handler.record_person(@grace.id, **PROVENANCE, employment_status: "employed")
      end

      taken = locks_taken { OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant) }

      expected = [ @ada.id, @grace.id ].sort.flat_map { [ [ structure_stream, true ], [ person_stream(it), false ] ] }
      assert_equal expected, taken
    end

    should "refuse a fold that names no lock it knows" do
      assert_raises(ArgumentError) { OrgGraph::Projections::PeopleColumns.fold!(tenant: @tenant, lock: :none) }
    end

    should "refuse a fold that says the structure's lock is held when it isn't" do
      as_tenant { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer") }
      as_tenant { Person.where(id: @ada.id).update_all(job_title: "Stale") }

      assert_raises(ArgumentError) { OrgGraph::Projections::PeopleColumns.fold!(tenant: @tenant, lock: :structure_held) }
      assert_equal "Stale", columns(@ada).first
    end

    should "leave a replay with nothing to write" do
      as_tenant { @handler.record_person(@ada.id, **PROVENANCE, employment_status: "left", title: "Designer") }
      as_tenant { Person.where(id: @ada.id).update_all(job_title: "Stale") }

      Projections::Replayer.replay(projection_class: OrgGraph::Projections::PeopleColumns, tenant: @tenant)

      assert_equal [ "Stale", nil, "inactive" ], columns(@ada)
    end

    should "rebuild the same columns from the streams" do
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer", manager_id: @grace.id)
        @handler.record_person(@grace.id, **PROVENANCE, employment_status: "employed", title: "Lead")
        @handler.change_title(@ada.id, "Senior designer", **PROVENANCE)
        @handler.leave(@grace.id, provider: "espalia", effective_on: "2026-03-01")
      end
      before = snapshot_read_models(OrgGraph::Projections::PeopleColumns, @tenant)

      OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::PeopleColumns, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::PeopleColumns, @tenant)
      assert_equal [ "Senior designer", @grace.id, "active" ], columns(@ada)
    end
  end

  context "a rebuild from another event store" do
    setup do
      @tenant.update!(org_graph_people_projected_at: Time.current)
      @elsewhere = RubyEventStore::Client.new(repository: RubyEventStore::InMemoryRepository.new)
      as_tenant do
        @handler.record_person(@ada.id, **PROVENANCE, employment_status: "employed", title: "Designer", manager_id: @grace.id)
        @handler.record_person(@grace.id, **PROVENANCE, employment_status: "employed", title: "Lead")
      end
      copy_streams(@tenant, @ada, @grace)
      as_tenant { @handler.change_title(@ada.id, "Senior designer", **PROVENANCE) }
    end

    should "write the columns that store's streams end on, through Replayer.rebuild" do
      Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::PeopleColumns, tenant: @tenant, event_store: @elsewhere)

      assert_equal [ "Designer", @grace.id, "active" ], columns(@ada)
      assert_same Rails.configuration.event_store, Projections::Replayer.event_store
    end

    should "write the columns that store's streams end on, through GlobalReplayer.replay_all" do
      Projections::GlobalReplayer.replay_all(tenant: @tenant, event_store: @elsewhere)

      assert_equal [ "Designer", @grace.id, "active" ], columns(@ada)
    end

    should "find each tenant's people by the event's own tenant, with two tenants in the store" do
      other = create(:tenant, org_graph_people_projected_at: Time.current)
      bob = ActsAsTenant.with_tenant(other) do
        create(:person, tenant: other, job_title: "Engineer").tap do
          @handler.record_person(it.id, **PROVENANCE, employment_status: "employed", title: "Analyst")
        end
      end
      copy_streams(other, bob)

      found = -> { [ @tenant, other ].map { OrgGraph::Projections::PeopleColumns.recorded_person_ids(it).sort } }

      assert_equal [ [ @ada.id, @grace.id ].sort, [ bob.id ] ], Projections::Replayer.with_event_store(@elsewhere, &found)
      assert_equal found.call, Projections::Replayer.with_event_store(@elsewhere, &found)
    end
  end

  private

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def copy_streams(tenant, *people)
    people.each do |person|
      stream = EventStreamNaming.person_stream(person.id, tenant:)
      @elsewhere.append(Rails.configuration.event_store.read.stream(stream).to_a, stream_name: stream)
    end
  end

  def columns(person)
    as_tenant { person.reload.slice(*OrgGraph::Projections::PeopleColumns::COLUMNS).values }
  end

  def fold(lock)
    ActiveRecord::Base.transaction do
      as_tenant { OrgGraph::Repository.new.lock_structure } if lock == :structure_held
      OrgGraph::Projections::PeopleColumns.fold!(tenant: @tenant, lock:)
    end
  end

  def structure_stream = as_tenant { EventStreamNaming.org_structure_stream }

  def person_stream(id) = EventStreamNaming.person_stream(id, tenant: @tenant)

  def people_rows
    Person.unscoped.where(tenant_id: @tenant.id).pluck(:id, *OrgGraph::Projections::PeopleColumns::COLUMNS, :forgotten_at)
          .to_h { |id, *values| [ id, values ] }
  end

  def stream(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: @tenant)).to_a
  end

  # What a rebuild wrote before the reset folded each stream: every recorded
  # person cleared, then every event of the tenant through the live handler.
  def reset_and_replay_every_event
    projection = OrgGraph::Projections::PeopleColumns.new
    as_tenant do
      Person.where(id: OrgGraph::Projections::PeopleColumns.recorded_person_ids(@tenant)).update_all(job_title: nil, manager_id: nil, status: "active")
      Rails.configuration.event_store.read.of_type(OrgGraph::Projections::PeopleColumns.handled_events).each do |event|
        projection.call(event) if event.metadata[:tenant_id] == @tenant.id
      end
    end
  end

  def forget(person)
    admin = create(:tenant_user, tenant: @tenant, role: :admin)
    requested_by = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
    as_tenant { OrgGraph::Forgetting.new(@tenant, hris: nil).forget(person.id, requested_by:, before_due: true) }
  end
end
