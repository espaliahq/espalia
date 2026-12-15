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

  setup do
    @tenant = create(:tenant, :with_hibob_config)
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

  should "require a provider to implement fetch_field_catalogue" do
    assert_raises(NotImplementedError) { Hris::BaseAdapter.new(@tenant).fetch_field_catalogue }
  end
end
