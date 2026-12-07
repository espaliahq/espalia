# frozen_string_literal: true

require "test_helper"
require_relative "../../support/two_connection_race"

# A transactional test would hold every lock its reset took until teardown,
# so this one commits, and purges the tenant afterwards.
class Projections::GlobalReplayerLocksTest < ActiveSupport::TestCase
  include TwoConnectionRace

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
end
