# frozen_string_literal: true

require "test_helper"

class Hris::BaseAdapterTest < ActiveSupport::TestCase
  class CountingAdapter < Hris::BaseAdapter
    attr_reader :fetches
    attr_accessor :failure, :fields

    def provider_name = "counting"

    def fetch_field_catalogue
      @fetches = fetches.to_i + 1
      raise failure if failure

      fields || [ Hris::Field.new(id: "work.title", name: "Job title", kind: :text) ]
    end
  end

  class AbsenceOnlyAdapter < Hris::BaseAdapter
    def provider_name = "hibob"
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
  end

  def absent(ids, **) = ActsAsTenant.with_tenant(@tenant) { @adapter.send(:absent_people, ids, @result, **).pluck(:external_id) }

  def held_issue = ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.leavings_held || flunk("no leavings_held row") }

  def held_counts = held_issue.counts.slice(*HrisSyncIssue::HELD_COUNTS)

  def people(*external_ids) = ActsAsTenant.with_tenant(@tenant) { Person.where(external_id: external_ids).to_a }

  # What an admin's confirmation copies from the hold it answers.
  def confirm_hold(counts: held_counts)
    hold = held_issue
    ActsAsTenant.with_tenant(@tenant) do
      create(:hris_leavings_confirmation, hold_id: hold.id, provider: hold.provider, counts:,
                                          people_digest: hold.held_people_digest, hold_first_seen_on: hold.first_seen_on)
    end
  end

  # Ends the run as a sync does: each leaving it let through is written, then the confirmation settles.
  # This adapter writes no events, so each write stands in for one that leaves the person.
  def settle
    ActsAsTenant.with_tenant(@tenant) do
      _, _, let_through = @adapter.instance_variable_get(:@confirmed_leavings)
      _, under_brake = @adapter.instance_variable_get(:@leavings_to_write)
      @adapter.stub(:left_in_this_run?, true) do
        @adapter.stub(:left_in_org_graph?, true) do
          [ *let_through&.values&.flatten, *under_brake ].each { |id| @adapter.send(:write_confirmed_leaving, id) { 1 } }
        end
      end
      @adapter.send(:apply_confirmed_leavings, @result)
    end
  end

  # Records someone in the Org Graph as employed under HiBob, so {#leave_in_org_graph} writes a real leaving.
  def employ_in_org_graph(person)
    ActsAsTenant.with_tenant(@tenant) do
      system = OrgGraph::Authorization::SYSTEM
      OrgGraph::StructureCommandHandler.new(actor: system).claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      OrgGraph::CommandHandler.new(actor: system).sync_person(person.id, provider: "hibob", effective_on: "2026-11-01",
                                                                         employment_status: "employed", started_on: "2025-06-01")
    end
  end

  # @return [Integer] the events written
  def leave_in_org_graph(person)
    OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).record_absence(person.id, provider: "hibob", effective_on: "2026-12-01")
  end

  # Ends a run the brake let through with these people's leavings refused and the rest written.
  def settle_refusing(*external_ids)
    refused = people(*external_ids).map(&:id)
    ActsAsTenant.with_tenant(@tenant) do
      _, decided = @adapter.instance_variable_get(:@leavings_to_write)
      @adapter.stub(:left_in_org_graph?, ->(id) { refused.exclude?(id) }) do
        decided.to_a.each do |id|
          @adapter.send(:write_confirmed_leaving, id) { refused.include?(id) ? raise(OrgGraph::ProviderRefused, "refused") : 1 }
        rescue OrgGraph::ProviderRefused
          next
        end
      end
      @adapter.send(:apply_confirmed_leavings, @result)
    end
  end

  def unwritten_ids
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.where(kind: "leaving_unwritten").pluck(:person_id).sort }
  end

  def next_sync
    @adapter = AbsenceOnlyAdapter.new(@tenant)
    @result = { errors: [] }
  end

  # The test environment's null store caches nothing.
  def run(...)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) { super }
  end

  context "#field_catalogue" do
    should "fetch once and serve the cached catalogue after" do
      adapter = CountingAdapter.new(@tenant)

      2.times { assert_equal [ "Job title" ], adapter.field_catalogue.map(&:name) }
      assert_equal 1, adapter.fetches
    end

    should "fetch again once the catalogue expires" do
      adapter = CountingAdapter.new(@tenant)
      adapter.field_catalogue

      travel(Hris::BaseAdapter::FIELD_CATALOGUE_TTL + 1.minute) { adapter.field_catalogue }

      assert_equal 2, adapter.fetches
    end

    should "keep each tenant's catalogue apart" do
      CountingAdapter.new(@tenant).field_catalogue
      other = CountingAdapter.new(create(:tenant, :with_hibob_config))

      other.field_catalogue

      assert_equal 1, other.fetches
    end

    should "fetch afresh after the tenant connects another HRIS account" do
      CountingAdapter.new(@tenant).field_catalogue
      @tenant.update!(hris_credentials: { "service_user_id" => "another-account", "api_token" => "t" })

      adapter = CountingAdapter.new(@tenant.reload)
      adapter.field_catalogue

      assert_equal 1, adapter.fetches
    end

    should "serve a cached catalogue with the same frozen values as a fresh one" do
      adapter = CountingAdapter.new(@tenant)
      fresh = adapter.field_catalogue

      cached = adapter.field_catalogue

      assert_equal fresh, cached
      assert cached.all? { it.values.frozen? }
    end

    should "raise an HRIS error and cache nothing, so the next call tries again" do
      adapter = CountingAdapter.new(@tenant)
      adapter.failure = Hris::Hibob::Errors::ApiError.new(status: 503, body: "down")

      assert_raises(Hris::Hibob::Errors::ApiError) { adapter.field_catalogue }
      adapter.failure = nil

      assert_equal [ "Job title" ], adapter.field_catalogue.map(&:name)
      assert_equal 2, adapter.fetches
    end

    should "never serve a catalogue cached before the field gained its category and type" do
      adapter = CountingAdapter.new(@tenant)
      key = adapter.send(:field_catalogue_cache_key)
      Rails.cache.write([ *key[0...-1], "id,name,kind,values,id,name" ], [ { id: "work.title", name: "Old", kind: :text, values: [] } ])

      assert_equal [ "Job title" ], adapter.field_catalogue.map(&:name)
      assert_equal 1, adapter.fetches
    end
  end

  context "#selectable_field!" do
    setup do
      @adapter = CountingAdapter.new(@tenant)
      @adapter.fields = [
        Hris::Field.new(id: "work.title", name: "Job title", kind: :list, category: "work", field_type: "list"),
        Hris::Field.new(id: "home.city", name: "City", kind: :text, category: "home", field_type: "text"),
        Hris::Field.new(id: "work.startDate", name: "Start date", kind: :text, category: "work", field_type: "date")
      ]
    end

    should "give the catalogue field a level or a fact may read" do
      assert_equal "Job title", @adapter.selectable_field!("work.title").name
    end

    should "refuse a field the catalogue holds but may not be read" do
      error = assert_raises(Hris::FieldRefused) { @adapter.selectable_field!("home.city") }

      assert_equal "home.city", error.field_id
    end

    should "name both conditions when a work field fails on its type" do
      error = assert_raises(Hris::FieldRefused) { @adapter.selectable_field!("work.startDate") }

      assert_equal %(The HRIS field "work.startDate" can't be used. Choose a work field of a list or text type.), error.message
    end

    should "refuse a field the catalogue doesn't hold, and a blank one" do
      assert_raises(Hris::FieldRefused) { @adapter.selectable_field!("work.missing") }
      assert_raises(Hris::FieldRefused) { @adapter.selectable_field!(nil) }
      assert_raises(Hris::FieldRefused) { @adapter.selectable_field!("") }
    end

    should "refuse when the catalogue can't be read" do
      @adapter.failure = Hris::Hibob::Errors::ApiError.new(status: 503, body: "down")

      assert_raises(Hris::Hibob::Errors::ApiError) { @adapter.selectable_field!("work.title") }
    end
  end

  context "#absent_people" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
      end
      @adapter = AbsenceOnlyAdapter.new(@tenant)
      @result = { errors: [] }
    end

    should "brake a provider that calls it without hold_leavings?" do
      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3])
      assert_equal [ "6 of 10 employed people would leave at once (6 missing from HiBob, 0 marked inactive), " \
                     "more than 10% and 5 people, so no one was marked as left. " \
                     "If this is a real change, an admin can let these leavings through once from the HRIS page." ],
        @result[:errors].map { it[:error] }
    end

    should "count the people marked inactive it is told of" do
      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], turning_inactive: people("syn-4", "syn-5", "syn-6"))
      assert_match(/\A6 of 10 employed people would leave at once \(3 missing from HiBob, 3 marked inactive\)/, @result[:errors].sole[:error])
    end

    should "keep the first verdict of a sync, and report it once" do
      turning = people("syn-4", "syn-5", "syn-6")
      ActsAsTenant.with_tenant(@tenant) { assert @adapter.send(:hold_leavings?, %w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], turning, @result) }

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6])
      assert_equal 1, @result[:errors].size
    end

    should "decide afresh for the next sync's result" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      @result = { errors: [] }

      assert_equal %w[syn-9], absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7 syn-8])
      assert_empty @result[:errors]
    end

    should "return the people missing when no more than 5 are" do
      assert_equal %w[syn-5 syn-6 syn-7 syn-8 syn-9].sort, absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4]).sort
      assert_empty @result[:errors]
    end

    should "name the provider by its label when the response holds nobody" do
      assert_empty absent([])
      assert_equal [ "HiBob returned nobody, so no one was marked as left" ], @result[:errors].map { it[:error] }
    end

    context "recording what the brake held" do
      setup { travel_to Time.zone.local(2026, 12, 1, 12) }

      should "write one row for the tenant, by counts alone" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])

        issue = held_issue
        assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, held_counts)
        assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 1) ], [ issue.first_seen_on, issue.last_seen_on ]
        assert_equal [ nil, nil, nil ], [ issue.person_id, issue.unit_id, issue.user_id ]
      end

      should "count the people marked inactive it is told of" do
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], turning_inactive: people("syn-4", "syn-5", "syn-6"))

        assert_equal({ "would_leave" => 6, "missing" => 3, "inactive" => 3, "employed" => 10 }, held_counts)
      end

      should "keep the day it first held and move the day it last held" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        travel 2.days
        next_sync
        absent(%w[syn-0 syn-1 syn-2])

        issue = held_issue
        assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 3) ], [ issue.first_seen_on, issue.last_seen_on ]
        assert_equal 7, issue.counts["would_leave"]
      end

      should "keep it when the sync the brake lets through has every leaving refused" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-5", "syn-6", "syn-7", "syn-8", "syn-9")

        assert_equal 6, held_counts["would_leave"]
      end

      should "keep it when the sync the brake lets through has one leaving refused" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-9")

        assert held_issue
      end

      should "name each person whose leaving it let through and couldn't write" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-8", "syn-9")

        assert_equal people("syn-8", "syn-9").map(&:id).sort, unwritten_ids
      end

      should "not name someone whose leaving was written before the sync raised for them" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        raised_after = people("syn-9").sole.id
        ActsAsTenant.with_tenant(@tenant) do
          _, decided = @adapter.instance_variable_get(:@leavings_to_write)
          @adapter.stub(:left_in_org_graph?, true) do
            decided.to_a.each do |id|
              @adapter.send(:write_confirmed_leaving, id) { id == raised_after ? raise(ActiveRecord::StatementInvalid, "after the leaving") : 1 }
            rescue ActiveRecord::StatementInvalid
              next
            end
            @adapter.send(:apply_confirmed_leavings, @result)
          end
        end

        assert_empty unwritten_ids
        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "name only who the latest such sync couldn't write, keeping the day each was first seen" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-8", "syn-9")
        travel 1.day
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-9")

        issue = ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.find_by!(kind: "leaving_unwritten") }
        assert_equal [ people("syn-9").first.id, Date.new(2026, 12, 1), Date.new(2026, 12, 2) ],
                     [ issue.person_id, issue.first_seen_on, issue.last_seen_on ]
        assert_equal 1, unwritten_ids.size
      end

      should "clear them with the hold once a sync writes every leaving" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-9")
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle

        assert_empty unwritten_ids
      end

      should "clear them once a sync holds the leavings again" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle_refusing("syn-9")
        next_sync
        absent(%w[syn-0 syn-1 syn-2])

        assert held_issue
        assert_empty unwritten_ids
      end

      should "name nobody when no hold stands" do
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7])
        settle_refusing("syn-9")

        assert_empty unwritten_ids
      end

      should "clear one a run left standing when the next sync finds those people already left" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        ActsAsTenant.with_tenant(@tenant) { Person.where(external_id: %w[syn-5 syn-6 syn-7 syn-8 syn-9]).update_all(status: "inactive") }
        assert held_issue, "the run stopped after its writes, before the clear"
        next_sync

        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        assert_empty @adapter.instance_variable_get(:@leavings_to_write)[1], "nobody employed is left to leave"
        settle

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "clear it once the next sync the brake lets through has written its leavings" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        assert held_issue, "the hold stands until the run's leavings are written"
        settle

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "keep a hold another run recorded after the brake let this one through" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        provider = held_issue.provider
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        travel 1.second do
          ActsAsTenant.with_tenant(@tenant) do
            HrisSyncIssue.record_leavings_held(provider:, would_leave: 7, missing: 7, inactive: 0, employed: 10)
          end
        end
        settle

        assert_equal 7, held_counts["would_leave"]
      end

      should "keep a hold another run recorded again unchanged after the brake let this one through" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        hold = held_issue
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        travel 1.second do
          ActsAsTenant.with_tenant(@tenant) do
            HrisSyncIssue.record_leavings_held(provider: hold.provider, **hold.counts.symbolize_keys)
          end
        end
        settle

        assert_equal hold.id, held_issue.id
      end

      should "record a response that holds nobody as every employed person missing" do
        assert_empty absent([])

        assert_equal({ "would_leave" => 10, "missing" => 10, "inactive" => 0, "employed" => 10 }, held_counts)
        assert held_issue.returned_nobody?
        assert_equal [ "HiBob returned nobody, so no one was marked as left" ], @result[:errors].map { it[:error] }
      end

      should "clear what a response that held nobody recorded on the next sync the brake lets through" do
        absent([])
        assert held_issue
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
        settle

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "record nothing for a response that holds nobody when nobody is employed" do
        ActsAsTenant.with_tenant(@tenant) { Person.update_all(status: "inactive") }

        absent([])

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "clear the row on a response that holds nobody when nobody is employed" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        ActsAsTenant.with_tenant(@tenant) { Person.update_all(status: "inactive") }

        absent([])

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "count no one, and clear the row, while the provider may not write leavings" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        @adapter.define_singleton_method(:writes_leavings?) { false }

        assert_equal 6, absent(%w[syn-0 syn-1 syn-2 syn-3]).size
        assert_empty @result[:errors]
        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "record nothing for a response that holds nobody while the provider may not write leavings" do
        @adapter.define_singleton_method(:writes_leavings?) { false }

        absent([])

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "leave another tenant's row alone" do
        other = create(:tenant)
        ActsAsTenant.with_tenant(other) do
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 9, missing: 9, inactive: 0, employed: 20, today: Date.new(2026, 11, 1))
        end

        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])

        other_issue = ActsAsTenant.with_tenant(other) { HrisSyncIssue.leavings_held }
        assert_equal [ 9, Date.new(2026, 11, 1) ], [ other_issue.counts["would_leave"], other_issue.last_seen_on ]
      end
    end
  end

  context "a hold that stands while a release from before confirmations saves another account" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
      end
      next_sync
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      @tenant.update_columns(hris_credentials: { "service_user_id" => "svc-2", "api_token" => "another-token" })
      @confirmation, = ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.confirm!(held_issue, user_id: create(:user).id) }
      next_sync
    end

    should "let through, under the account confirmed, only the people its own lists show leaving" do
      assert_equal %w[syn-4 syn-5 syn-6 syn-7 syn-8 syn-9], absent(%w[syn-0 syn-1 syn-2 syn-3]).sort
      assert_equal 1, @confirmation.reload.attempts.size
    end

    should "let nobody leave, and void it, once that account's lists show anyone else leaving" do
      assert_empty absent(%w[syn-0 syn-1 syn-2])
      assert @confirmation.reload.voided?
    end
  end

  should "take nothing and void nothing in a run that began under an account since replaced" do
    ActsAsTenant.with_tenant(@tenant) do
      10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
    end
    stale = AbsenceOnlyAdapter.new(@tenant)
    @tenant.update_hris!(service_user_id: "another-service-user")
    next_sync
    absent(%w[syn-0 syn-1 syn-2 syn-3])
    confirmation, = ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.confirm!(held_issue, user_id: create(:user).id) }

    @adapter = stale
    assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3])

    assert confirmation.reload.pending?
    assert_empty confirmation.attempts
  end

  context "a run under the brake that the stored settings still drive" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
      end
      next_sync
    end

    should "clear nothing at its end while no hold stands" do
      assert_equal %w[syn-9], absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7 syn-8])
      assert_equal [], @adapter.instance_variable_get(:@leavings_to_write).last
      settle

      assert_nil ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.leavings_held }
    end

    should "clear the hold it weighed at its end" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      hold = held_issue
      next_sync
      assert_equal %w[syn-9], absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7 syn-8])
      assert_equal [ [ hold.id, hold.updated_at ] ], @adapter.instance_variable_get(:@leavings_to_write).last
      settle

      assert_nil ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.leavings_held }
    end
  end

  should "write nothing to the hold or a confirmation, whatever its response, in a run the stored settings no longer drive" do
    outcomes = {
      "confirmed" => -> { absent(%w[syn-0 syn-1 syn-2 syn-3]) && settle },
      "under the brake" => -> { absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7 syn-8]) && settle },
      "empty with people employed" => -> { absent([]) },
      "empty with nobody employed" => lambda {
        ActsAsTenant.with_tenant(@tenant) { Person.update_all(status: "inactive") }
        absent([])
      },
      "stopped, as its HRIS no longer holds employment status" => -> { @adapter.stub(:writes_leavings?, false) { absent(%w[syn-0]) } },
      "an unwritable Org Graph" => lambda {
        @adapter.stub(:org_graph_writable?, false) { absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6 syn-7 syn-8]) && absent(%w[syn-0]) }
      }
    }
    changes = { "another account" => -> { @tenant.update_hris!(service_user_id: "another-service-user") },
                "the sync turned off and on" => lambda {
                  @tenant.update_hris!(settings: { sync_enabled: false })
                  @tenant.update_hris!(settings: { sync_enabled: true })
                } }

    changes.each do |change, make|
      outcomes.each do |outcome, run|
        @tenant = create(:tenant, :with_hibob_config)
        ActsAsTenant.with_tenant(@tenant) do
          10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
        end
        stale = AbsenceOnlyAdapter.new(@tenant)
        make.call
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        hold = held_issue
        confirmation, = ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.confirm!(hold, user_id: create(:user).id) }

        @adapter = stale
        @result = { errors: [] }
        run.call

        assert_equal [ hold.id, hold.updated_at ], [ held_issue.id, held_issue.updated_at ], "#{change}, #{outcome}: the hold changed"
        assert confirmation.reload.pending?, "#{change}, #{outcome}: the confirmation was settled"
        assert_empty confirmation.attempts, "#{change}, #{outcome}: the confirmation was attempted"
      end
    end
  end

  context "a confirmed hold" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        10.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
      end
      next_sync
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      @confirmation = confirm_hold
      next_sync
    end

    should "let nobody leave, and void it, once a release from before confirmations saved another account" do
      @tenant.update_columns(hris_credentials: { "service_user_id" => "svc-2", "api_token" => "another-token" })
      next_sync

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3])
      assert_equal [ "voided", 0 ], [ @confirmation.reload.outcome, @confirmation.attempts.size ]
      assert held_issue, "the run holds them again, for the account it read"
    end

    should "let the same people leave, recording the attempt, and settle it applied with the run's counts" do
      assert_equal %w[syn-4 syn-5 syn-6 syn-7 syn-8 syn-9], absent(%w[syn-0 syn-1 syn-2 syn-3]).sort
      assert_empty @result[:errors]
      @confirmation.reload
      assert_equal [ "pending", 1 ], [ @confirmation.outcome, @confirmation.attempts.size ]
      assert held_issue, "the hold stands until the run ends"

      settle

      @confirmation.reload
      assert_equal "applied", @confirmation.outcome
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, @confirmation.settled_counts)
      assert_equal @confirmation.attempts.sole["correlation_id"], @confirmation.settled_correlation_id
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "stop counting someone among the leavings a run under the brake still has to write once the Org Graph holds them as left" do
      @adapter.instance_variable_set(:@leavings_to_write, [ @result, people("syn-8", "syn-9").map(&:id).to_set, nil ])

      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_org_graph?, true) { @adapter.send(:leaving_written, people("syn-8").sole.id) }
      end

      assert_equal [ people("syn-9").sole.id ], @adapter.instance_variable_get(:@leavings_to_write)[1].to_a
    end

    should "not name someone under the brake whose leaving the Org Graph commits after the run first checks" do
      late, still = people("syn-8", "syn-9").map(&:id)
      checks = Hash.new(0)
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.instance_variable_set(:@leavings_to_write, [ @result, Set[late, still], HrisSyncIssue.leavings_held_seen ])
        @adapter.stub(:left_in_org_graph?, ->(id) { id == late && (checks[id] += 1) > 1 }) do
          @adapter.send(:clear_hold_once_leavings_written, @result)
        end
      end

      assert_equal [ still ], unwritten_ids
    end

    should "look again under each person's stream lock once it has recorded whom it missed" do
      late = people("syn-8").sole.id
      statements = []
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.instance_variable_set(:@leavings_to_write, [ @result, Set[late], HrisSyncIssue.leavings_held_seen ])
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
        @adapter.send(:clear_hold_once_leavings_written, @result)
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      recorded = statements.rindex { it.start_with?("INSERT INTO \"hris_sync_issues\"") }
      locked = statements.index { it.include?("pg_advisory_xact_lock(") }
      assert locked, "takes the person's stream lock"
      assert_operator recorded, :<, locked
    end

    should "stop naming someone who has left once the next sync records whom it missed" do
      left, still = people("syn-8", "syn-9")
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ left.id, still.id ], as_seen: HrisSyncIssue.leavings_held_seen)
        employ_in_org_graph(left)
        leave_in_org_graph(left)
        @adapter.instance_variable_set(:@leavings_to_write, [ @result, Set[left.id, still.id], HrisSyncIssue.leavings_held_seen ])
        @adapter.send(:clear_hold_once_leavings_written, @result)
      end

      assert_equal [ still.id ], unwritten_ids
    end

    should "stop naming someone an earlier sync couldn't mark as left once this one does, before it settles" do
      left_out = people("syn-4").sole
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ left_out.id ], as_seen: HrisSyncIssue.leavings_held_seen)
      end
      assert_equal [ left_out.id ], unwritten_ids

      absent(%w[syn-0 syn-1 syn-2 syn-3])
      employ_in_org_graph(left_out)
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, left_out.id) { leave_in_org_graph(left_out) } }
      end

      assert_empty unwritten_ids
      assert_equal "pending", @confirmation.reload.outcome
    end

    should "keep naming who it still couldn't mark as left when it falls short" do
      written, refused = people("syn-4", "syn-5")
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ written.id, refused.id ], as_seen: HrisSyncIssue.leavings_held_seen)
      end

      absent(%w[syn-0 syn-1 syn-2 syn-3])
      employ_in_org_graph(written)
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, written.id) { leave_in_org_graph(written) } }
        @adapter.send(:apply_confirmed_leavings, @result)
      end

      assert_equal "attempted", @confirmation.reload.outcome
      assert_equal people("syn-5", "syn-6", "syn-7", "syn-8", "syn-9").map(&:id).sort, unwritten_ids
      assert_includes unwritten_ids, refused.id
    end

    should "name whom it couldn't mark as left when it falls short, beside the hold it marks" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      written = people("syn-4", "syn-5")
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { written.each { |person| @adapter.send(:write_confirmed_leaving, person.id) { 1 } } }
        @adapter.send(:apply_confirmed_leavings, @result)
      end

      assert_equal [ "attempted", @confirmation.id ], [ @confirmation.reload.outcome, held_issue.shortfall_of ]
      assert_equal people("syn-6", "syn-7", "syn-8", "syn-9").map(&:id).sort, unwritten_ids
    end

    should "not name someone whose leaving committed though their sync raised after it" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      committed = people("syn-6").sole.id
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, people("syn-4").sole.id) { 1 } }
        @adapter.stub(:left_in_org_graph?, ->(id) { id == committed }) { @adapter.send(:apply_confirmed_leavings, @result) }
      end

      assert_equal people("syn-5", "syn-7", "syn-8", "syn-9").map(&:id).sort, unwritten_ids
    end

    should "not name someone the Org Graph records as left while it names whom it missed" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      left_since = people("syn-5").sole.id
      checks = Hash.new(0)
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, people("syn-4").sole.id) { 1 } }
        @adapter.stub(:left_in_org_graph?, ->(id) { id == left_since && (checks[id] += 1) > 1 }) { @adapter.send(:apply_confirmed_leavings, @result) }
      end

      assert_equal people("syn-6", "syn-7", "syn-8", "syn-9").map(&:id).sort, unwritten_ids
    end

    should "name nobody when another sync recorded the hold again before it fell short" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, people("syn-4").sole.id) { 1 } }
        @adapter.stub(:settle_confirmed_leavings, lambda { |confirmation, _counts, written|
          confirmation.fall_short!(correlation_id: "another", counts: written)
          HrisSyncIssue.leavings_held.update!(counts: held_counts)
          @adapter.send(:record_confirmed_leavings_unwritten, confirmation)
          true
        }) { @adapter.send(:apply_confirmed_leavings, @result) }
      end

      assert_empty unwritten_ids
    end

    should "name nobody when its confirmation was withdrawn during the run" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      ActsAsTenant.with_tenant(@tenant) do
        @adapter.stub(:left_in_this_run?, true) { @adapter.send(:write_confirmed_leaving, people("syn-4").sole.id) { 1 } }
        HrisLeavingsConfirmation.void_pending!(reason: "operator")
        @adapter.send(:apply_confirmed_leavings, @result)
      end

      assert_empty unwritten_ids
    end

    should "apply although the hold row carries more than the four counts" do
      assert_operator held_issue.counts.keys.size, :>, HrisSyncIssue::HELD_COUNTS.size
      @confirmation.update_columns(counts: held_issue.counts)

      assert_equal 6, absent(%w[syn-0 syn-1 syn-2 syn-3]).size
      settle

      assert_equal "applied", @confirmation.reload.outcome
    end

    should "hold, and void it, when one person is swapped for another" do
      digest = held_issue.held_people_digest

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-4])

      assert_equal "voided", @confirmation.reload.outcome
      assert_empty @confirmation.attempts
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, held_counts)
      assert_not_equal digest, held_issue.held_people_digest
    end

    should "hold, and void it, when the counts move" do
      assert_empty absent(%w[syn-0 syn-1 syn-2])

      assert_equal "voided", @confirmation.reload.outcome
      assert_equal 7, held_counts["would_leave"]
    end

    should "stay pending with its attempt when the run ends before it settles, and let the same people through next" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      next_sync

      assert_equal 6, absent(%w[syn-0 syn-1 syn-2 syn-3]).size
      settle

      @confirmation.reload
      assert_equal [ "applied", 2 ], [ @confirmation.outcome, @confirmation.attempts.size ]
    end

    should "settle it attempted on the next sync after an unsettled attempt when the people differ" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      next_sync

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-4])

      @confirmation.reload
      assert_equal [ "attempted", 1 ], [ @confirmation.outcome, @confirmation.attempts.size ]
    end

    should "settle it attempted when a different hold replaces it after an unsettled attempt" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      next_sync

      assert_empty absent([ "syn-0" ])

      @confirmation.reload
      assert_equal [ "attempted", 1 ], [ @confirmation.outcome, @confirmation.attempts.size ]
      assert_equal 9, held_counts["would_leave"]
    end

    should "settle it attempted when the hold clears after an unsettled attempt" do
      absent(%w[syn-0 syn-1 syn-2 syn-3])
      next_sync

      assert_empty absent(Array.new(10) { "syn-#{it}" })
      settle

      @confirmation.reload
      assert_equal [ "attempted", 1 ], [ @confirmation.outcome, @confirmation.attempts.size ]
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "void it as below_brake, with what the run read, and let the leavings through, once more people are employed" do
      ActsAsTenant.with_tenant(@tenant) do
        60.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "new-#{i}", status: "active") }
      end
      present = %w[syn-0 syn-1 syn-2 syn-3] + Array.new(60) { "new-#{it}" }

      assert_equal %w[syn-4 syn-5 syn-6 syn-7 syn-8 syn-9], absent(present).sort

      @confirmation.reload
      assert_equal [ "voided", "below_brake" ], [ @confirmation.outcome, @confirmation.void_reason ]
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 70 }, @confirmation.settled_counts)
      assert_empty @confirmation.attempts
    end

    should "void it as below_brake, reading no one leaving, when every person returns" do
      assert_empty absent(Array.new(10) { "syn-#{it}" })

      @confirmation.reload
      assert_equal [ "voided", "below_brake" ], [ @confirmation.outcome, @confirmation.void_reason ]
      assert_equal 0, @confirmation.settled_counts["would_leave"]
    end

    should "never let a later, different hold through" do
      absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])
      assert_equal "voided", @confirmation.reload.outcome
      next_sync

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3])
      assert held_issue
    end

    should "hold, and void it with what the run read, on a response that holds nobody" do
      assert_empty absent([])

      @confirmation.reload
      assert_equal [ "voided", "hold_changed" ], [ @confirmation.outcome, @confirmation.void_reason ]
      assert_equal({ "would_leave" => 10, "missing" => 10, "inactive" => 0, "employed" => 10 }, @confirmation.settled_counts)
      assert held_issue.returned_nobody?
    end

    should "void it, and drop the hold it answers, when recording a response that holds nobody fails" do
      HrisSyncIssue.stub(:record_leavings_held, ->(**) { HrisSyncIssue.connection.execute("SELECT 1/0") }) do
        error = assert_raises(ActiveRecord::StatementInvalid) { absent([]) }
        assert_match "division by zero", error.message
      end

      @confirmation.reload
      assert_equal [ "voided", "hold_changed" ], [ @confirmation.outcome, @confirmation.void_reason ]
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "keep it pending, and the hold it answers, when a sync dies while recording a response that holds nobody" do
      hold_before = held_issue.counts
      HrisSyncIssue.stub(:record_leavings_held, ->(**) { raise Interrupt }) do
        assert_raises(Interrupt) { absent([]) }
      end

      @confirmation.reload
      assert_equal [ "pending", nil ], [ @confirmation.outcome, @confirmation.settled_counts ]
      assert_equal hold_before, held_issue.counts
    end

    should "leave it pending, and hold, during a sync that can't write the Org Graph" do
      @adapter.define_singleton_method(:org_graph_writable?) { false }

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3])

      @confirmation.reload
      assert_equal [ "pending", 0 ], [ @confirmation.outcome, @confirmation.attempts.size ]
    end

    should "keep it pending, and offered, during a sync that can't write the Org Graph and brought someone back" do
      ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-10", status: "active") }
      @adapter.define_singleton_method(:org_graph_writable?) { false }

      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3 syn-10])

      assert_equal 11, held_counts["employed"]
      @confirmation.reload
      assert_equal [ "pending", 0 ], [ @confirmation.outcome, @confirmation.attempts.size ]
      assert @confirmation.stands_for?(held_issue), "the HRIS page no longer shows the confirmation"
    end

    should "void it during a sync that can't write the Org Graph and holds other leaving counts" do
      @adapter.define_singleton_method(:org_graph_writable?) { false }

      absent(%w[syn-0 syn-1 syn-2])

      assert_equal "voided", @confirmation.reload.outcome
    end

    should "void it during a sync that can't write the Org Graph and holds other people in the same counts" do
      @adapter.define_singleton_method(:org_graph_writable?) { false }

      absent(%w[syn-0 syn-1 syn-2 syn-4])

      assert_equal @confirmation.counts, held_counts
      assert_equal "voided", @confirmation.reload.outcome
    end

    should "name nobody and no digest in what the run reports" do
      absent(%w[syn-0 syn-1 syn-2 syn-4])

      assert_not_includes @result[:errors].sole[:error], held_issue.held_people_digest
      assert_not_includes held_issue.leavings_held_message, held_issue.held_people_digest
    end
  end

  should "require a provider to implement fetch_field_catalogue" do
    assert_raises(NotImplementedError) { Hris::BaseAdapter.new(@tenant).fetch_field_catalogue }
  end
end
