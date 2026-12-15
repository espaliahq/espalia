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
                     "more than 10% and 5 people, so no one was marked as left. If this is a real change, contact support." ],
        @result[:errors].map { it[:error] }
    end

    should "count the people marked inactive it is told of" do
      assert_empty absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], turning_inactive: 3)
      assert_match(/\A6 of 10 employed people would leave at once \(3 missing from HiBob, 3 marked inactive\)/, @result[:errors].sole[:error])
    end

    should "keep the first verdict of a sync, and report it once" do
      ActsAsTenant.with_tenant(@tenant) { assert @adapter.send(:hold_leavings?, %w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], 3, @result) }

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
        assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, issue.counts)
        assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 1) ], [ issue.first_seen_on, issue.last_seen_on ]
        assert_equal [ nil, nil, nil ], [ issue.person_id, issue.unit_id, issue.user_id ]
      end

      should "count the people marked inactive it is told of" do
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4 syn-5 syn-6], turning_inactive: 3)

        assert_equal({ "would_leave" => 6, "missing" => 3, "inactive" => 3, "employed" => 10 }, held_issue.counts)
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

      should "clear it on the next sync the brake lets through" do
        absent(%w[syn-0 syn-1 syn-2 syn-3])
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])

        ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      end

      should "record a response that holds nobody as every employed person missing" do
        assert_empty absent([])

        assert_equal({ "would_leave" => 10, "missing" => 10, "inactive" => 0, "employed" => 10 }, held_issue.counts)
        assert_equal [ "HiBob returned nobody, so no one was marked as left" ], @result[:errors].map { it[:error] }
      end

      should "clear what a response that held nobody recorded on the next sync the brake lets through" do
        absent([])
        assert held_issue
        next_sync
        absent(%w[syn-0 syn-1 syn-2 syn-3 syn-4])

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

  should "require a provider to implement fetch_field_catalogue" do
    assert_raises(NotImplementedError) { Hris::BaseAdapter.new(@tenant).fetch_field_catalogue }
  end
end
