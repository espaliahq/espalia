# frozen_string_literal: true

require "test_helper"

class OrgGraph::RepositoryTest < ActiveSupport::TestCase
  context "#with_person" do
    should "raise without a tenant context" do
      ActsAsTenant.without_tenant do
        assert_raises(ArgumentError) do
          OrgGraph::Repository.new.with_person(SecureRandom.uuid_v7) { }
        end
      end
    end

    should "yield a person aggregate" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        OrgGraph::Repository.new.with_person(SecureRandom.uuid_v7) do |person|
          assert_kind_of OrgGraph::PersonAggregate, person
        end
      end
    end

    should "hold the stream's lock while it loads and stores" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        before = advisory_locks
        held = nil
        OrgGraph::Repository.new.with_person(SecureRandom.uuid_v7) { held = advisory_locks }
        assert_operator held, :>, before
      end
    end

    should "share the structure stream's lock only when asked" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        shares = [ false, true ].map do |share_structure|
          share = nil
          OrgGraph::Repository.new.with_person(SecureRandom.uuid_v7, share_structure:) { share = advisory_lock_modes.include?("ShareLock") }
          share
        end

        assert_equal [ false, true ], shares
      end
    end
  end

  context "#fact_providers" do
    should "read the structure stream, whatever the projection holds" do
      tenant = create(:tenant)
      ActsAsTenant.with_tenant(tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.set_fact_provider("title", "hibob", effective_on: "2026-01-01")
        structure.set_fact_provider("title", "espalia", effective_on: "2026-02-01")
        structure.set_fact_provider("level", "hibob", effective_on: "2026-02-01")
        OrgGraph::Projections::Structure.reset!(tenant:)

        assert_equal({ "title" => "espalia", "level" => "hibob" }, OrgGraph::Repository.new.fact_providers)
      end
    end
  end

  context "#with_structure" do
    should "raise without a tenant context" do
      ActsAsTenant.without_tenant do
        assert_raises(ArgumentError) { OrgGraph::Repository.new.with_structure { } }
      end
    end

    should "yield the tenant's structure aggregate" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        OrgGraph::Repository.new.with_structure do |structure|
          assert_kind_of OrgGraph::StructureAggregate, structure
        end
      end
    end

    should "hold the stream's lock while it loads and stores" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        before = advisory_locks
        held = nil
        OrgGraph::Repository.new.with_structure { held = advisory_locks }
        assert_operator held, :>, before
      end
    end
  end

  context "#one_moment" do
    should "give every write in the block one time, and keep the outer time when called again inside it" do
      repository = OrgGraph::Repository.new
      store = Rails.configuration.event_store
      times = repository.one_moment do
        outer = store.metadata[:timestamp]
        travel 5.seconds
        [ outer, repository.one_moment { store.metadata[:timestamp] } ]
      end

      assert_not_nil times.first
      assert_equal times.first, times.last
      assert_nil store.metadata[:timestamp]
    end
  end

  context "#employment_timeline" do
    should "give no date for a leaving recorded with neither a leaving date nor an effective date" do
      tenant = create(:tenant)
      ActsAsTenant.with_tenant(tenant) do
        person_id = SecureRandom.uuid_v7
        event = OrgGraph::Events::PersonRecorded.new(data: { employment_status: "left", left_on: nil }, metadata: { tenant_id: tenant.id })
        Rails.configuration.event_store.append(event, stream_name: EventStreamNaming.person_stream(person_id))

        assert_equal [ [ nil, "left" ] ], OrgGraph::Repository.new.employment_timeline(person_id)
      end
    end

    should "date an employed record from its start, or else from when it was observed" do
      tenant = create(:tenant)
      ActsAsTenant.with_tenant(tenant) do
        started, observed = Array.new(2) { SecureRandom.uuid_v7 }
        record = ->(id, data) { OrgGraph::Events::PersonRecorded.new(data: { employment_status: "employed", effective_on: "2026-03-01" }.merge(data), metadata: { tenant_id: tenant.id }) }
        Rails.configuration.event_store.append(record.(started, started_on: "2026-03-04"), stream_name: EventStreamNaming.person_stream(started))
        Rails.configuration.event_store.append(record.(observed, started_on: nil), stream_name: EventStreamNaming.person_stream(observed))

        repository = OrgGraph::Repository.new
        assert_equal [ [ Date.new(2026, 3, 4), "employed" ] ], repository.employment_timeline(started)
        assert_equal [ [ Date.new(2026, 3, 1), "employed" ] ], repository.employment_timeline(observed)
      end
    end
  end

  def advisory_lock_modes
    ActiveRecord::Base.connection.select_values(<<~SQL)
      SELECT mode FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() ORDER BY mode
    SQL
  end

  def advisory_locks
    ActiveRecord::Base.connection.select_value(<<~SQL)
      SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()
    SQL
  end
end
