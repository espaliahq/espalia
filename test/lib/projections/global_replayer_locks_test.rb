# frozen_string_literal: true

require "test_helper"
require_relative "../../support/two_connection_race"
require_relative "../../support/around_resets"

# A transactional test would hold every lock its reset took until teardown,
# so this one commits, and purges the tenant afterwards.
class Projections::GlobalReplayerLocksTest < ActiveSupport::TestCase
  include TwoConnectionRace
  include AroundResets

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant)
    person_id, framework_id = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    event = PersonDevelopment::Events::EvidenceRecorded.new(
      data: { evidence_id: SecureRandom.uuid_v7, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 2,
              source: "self", evidence_type: "project_outcome", custom_type_label: nil, title: nil, content: "x",
              external_reference: nil, author_id: nil },
      metadata: { tenant_id: @tenant.id, person_id:, framework_id: }
    )
    Rails.configuration.event_store.append(event, stream_name: EventStreamNaming.person_development_stream(person_id, framework_id, tenant: @tenant))
  end

  teardown { purge(@tenant) if @tenant }

  should "hold no settings, grants or planning inputs lock while it replays" do
    held = nil
    spy = Object.new
    spy.define_singleton_method(:call) do |_event|
      held = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
        SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()
      SQL
    end

    PersonDevelopment::Projections::EvidenceCollection.stub(:new, ->(*) { spy }) do
      Projections::GlobalReplayer.replay_all(tenant: @tenant)
    end

    assert_equal 1, held, "only the tenant's streams lock should last the replay"
  end
  should "let go of the tenant's streams lock when it returns and when it raises" do
    during = nil
    test = self
    spy = Object.new
    spy.define_singleton_method(:call) { |_event| during = test.send(:tenant_streams_locks_held) }
    PersonDevelopment::Projections::EvidenceCollection.stub(:new, ->(*) { spy }) do
      Projections::GlobalReplayer.replay_all(tenant: @tenant)
    end

    assert_equal 1, during
    assert_equal 0, tenant_streams_locks_held

    around_resets(PersonDevelopment::Projections::EvidenceCollection, ->(*) { raise "reset failed" }) do
      assert_raises(RuntimeError) { Projections::GlobalReplayer.replay_all(tenant: @tenant) }
    end

    assert_equal 0, tenant_streams_locks_held
  end

  should "leave every projection as it was when a write keeps the tenant's streams" do
    key = ProjectionVersion.tenant_streams_lock_key(EventStreamNaming.org_structure_stream(tenant: @tenant)[ProjectionVersion::TENANT_PREFIX])
    cfg = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: cfg[:database], user: cfg[:username], password: cfg[:password],
                         host: cfg[:host], port: cfg[:port] }.compact)
    other.exec("SELECT pg_advisory_lock_shared(#{key})")
    reset = []
    stubs = Projections::Registry.classes.map do |klass|
      original = own_reset(klass)
      klass.define_singleton_method(:reset!) { |**kw| reset << klass::PROJECTION_NAME; original.bind_call(klass, **kw) }
      [ klass, original ]
    end

    error = ProjectionVersion.stub(:rebuild_wait, 0.2.seconds) do
      assert_raises(ProjectionVersion::LockUnavailable) { Projections::GlobalReplayer.replay_all(tenant: @tenant) }
    end

    assert_empty reset
    assert_match(/Nothing was reset or stamped\. Run it again\./, error.message)
  ensure
    stubs&.each { |klass, original| klass.singleton_class.define_method(:reset!, original) }
    other&.close
  end

  private

  # The class's own reset!, not the write catalogue's wrapper prepended over it:
  # putting the wrapper back as the class's own method leaves its super nothing to call.
  def own_reset(klass)
    method = klass.method(:reset!)
    method = method.super_method until method.owner == klass.singleton_class
    method.unbind
  end

  def tenant_streams_locks_held
    key = ProjectionVersion.tenant_streams_lock_key(EventStreamNaming.org_structure_stream(tenant: @tenant)[ProjectionVersion::TENANT_PREFIX])
    ActiveRecord::Base.uncached do
      ActiveRecord::Base.connection.select_value(<<~SQL.squish)
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND pid = pg_backend_pid()
          AND classid = #{(key >> 32) & 0xFFFFFFFF} AND objid = #{key & 0xFFFFFFFF} AND objsubid = 1
      SQL
    end
  end
end
