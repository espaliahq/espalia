# frozen_string_literal: true

require "test_helper"

class OrgGraph::StructureLockTest < ActiveSupport::TestCase
  LOW_HALF_TOP_BIT = 1 << 31

  setup { @repository = OrgGraph::Repository.new }

  teardown { ActsAsTenant.current_tenant = nil }

  # Postgres splits the key into two unsigned halves, so a negative key, or a
  # low half with its top bit set, is where a wrong split would miss the lock.
  {
    "a negative key whose low half has its top bit set" => ->(key) { key.negative? && key.anybits?(LOW_HALF_TOP_BIT) },
    "a positive key whose low half has its top bit clear" => ->(key) { key.positive? && key.nobits?(LOW_HALF_TOP_BIT) }
  }.each do |keyed, wanted|
    should "see the structure's lock taken through lock_structure, for a stream with #{keyed}" do
      tenant_whose_structure_key(&wanted)

      @repository.lock_structure(shared: true)

      assert @repository.holds_structure_lock?
    end

    should "see the structure's lock taken exclusively, for a stream with #{keyed}" do
      tenant_whose_structure_key(&wanted)

      @repository.lock_structure

      assert @repository.holds_structure_lock?
    end
  end

  should "not see the lock before it is taken, or another tenant's, or a person's" do
    other = create(:tenant)
    ActsAsTenant.with_tenant(other) { @repository.lock_structure }
    ActsAsTenant.current_tenant = create(:tenant)
    @repository.lock_person(SecureRandom.uuid_v7)

    assert_not @repository.holds_structure_lock?
  end

  should "answer no when the query fails" do
    ActsAsTenant.current_tenant = create(:tenant)
    @repository.lock_structure
    failing = ->(*) { raise ActiveRecord::StatementInvalid, "pg_locks unreadable" }

    ActiveRecord::Base.connection.stub(:select_value, failing) { assert_not @repository.holds_structure_lock? }
  end

  should "answer no when the query returns no row" do
    ActsAsTenant.current_tenant = create(:tenant)
    @repository.lock_structure

    ActiveRecord::Base.connection.stub(:select_value, nil) { assert_not @repository.holds_structure_lock? }
  end

  should "not answer from the query cache once the lock is taken" do
    ActsAsTenant.current_tenant = create(:tenant)

    ActiveRecord::Base.cache do
      assert_not @repository.holds_structure_lock?
      ActiveRecord::Base.connection.raw_connection.exec("SELECT pg_advisory_xact_lock(#{@repository.send(:stream_lock_key, EventStreamNaming.org_structure_stream)})")

      assert @repository.holds_structure_lock?
    end
  end

  should "see a shared lock as held, but not as held exclusively" do
    ActsAsTenant.current_tenant = create(:tenant)
    @repository.lock_structure(shared: true)

    assert @repository.holds_structure_lock?
    assert_not @repository.holds_structure_lock?(exclusively: true)
  end

  should "see an exclusive lock as held exclusively" do
    ActsAsTenant.current_tenant = create(:tenant)
    @repository.lock_structure

    assert @repository.holds_structure_lock?(exclusively: true)
  end

  should "be asked only by guards that refuse a caller, never to decide whether to take a lock" do
    askers = Dir[Rails.root.join("{app,lib}/**/*.rb")].select { File.read(it).include?("holds_structure_lock?") }

    assert_equal %w[app/contexts/org_graph/authorization.rb app/contexts/org_graph/projections/people_columns.rb app/contexts/org_graph/repository.rb],
                 askers.map { Pathname(it).relative_path_from(Rails.root).to_s }.sort
  end

  private

  # Makes tenants until one's structure stream has the key wanted, and leaves it current.
  def tenant_whose_structure_key
    50.times do
      ActsAsTenant.current_tenant = create(:tenant)
      key = ActiveRecord::Base.connection.select_value("SELECT #{@repository.send(:stream_lock_key, EventStreamNaming.org_structure_stream)}")
      return if yield(key)
    end
    flunk "no tenant in 50 had a structure stream with the key wanted"
  end
end
