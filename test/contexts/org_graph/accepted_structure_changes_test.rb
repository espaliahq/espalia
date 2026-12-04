# frozen_string_literal: true

require "test_helper"

# Dated structure rules
# ([#498](https://github.com/espaliahq/espalia/issues/498)) refuse more
# back-dated changes, but never one a stream already holds. Each recorded
# stream is replayed an event at a time, and before each event the command
# that wrote it runs again as a dry run against the state before it, so any
# refusal names the event.
class OrgGraph::AcceptedStructureChangesTest < ActiveSupport::TestCase
  FIXTURES = %w[legacy_org_structure records declared_structures one_day_reorganisation].freeze
  FIXTURE_TENANT = "01a1d95d-7b58-71c7-b4a0-9a980c3e2b2b"

  Stored = TeamPlanning::NameSealing::StoredEvent

  setup { @tenant = create(:tenant) }

  FIXTURES.each do |name|
    should "accept again every change #{name} holds" do
      structure = OrgGraph::StructureAggregate.new
      batch = nil
      checked = 0
      events(name).each do |event|
        data = event.data
        batch = nil unless event.is_a?(OrgGraph::Events::UnitKindChanged) && batch&.call(data)
        unless batch
          if (command = command_for(event))
            assert_nil refusal(structure, &command), "#{name}: #{event.class.name.demodulize} #{data.to_json} is now refused"
            checked += 1
          end
          batch = conversion_batch(event)
        end
        structure.apply(event)
      end

      assert_operator checked, :>, 0
    end
  end

  should "check a declaration, a withdrawal, moves in and out, and a nested structure in the declared fixture" do
    kinds = events("declared_structures").map { it.class.name.demodulize }.tally

    assert_operator kinds["TaxonomyDefined"], :>=, 5
    assert_operator kinds["UnitMoved"], :>=, 3
  end

  private

  # Read back through the event store, so each event carries the shape a
  # load gives the aggregate.
  def events(name)
    ActsAsTenant.with_tenant(@tenant) do
      stream = "#{EventStreamNaming.org_structure_stream}-#{name}"
      JSON.parse(Rails.root.join("test/fixtures/files/event_store/#{name}.json").read)
          .select { OrgGraph::StructureAggregate.on_methods.key?(it["event_type"]) }.each.with_index do |event, position|
        Stored.create!(event.slice("event_id", "event_type", "data", "created_at", "valid_at")
                            .merge("metadata" => event["metadata"].sub(FIXTURE_TENANT, @tenant.id)))
        Stored.connection.exec_insert(
          "INSERT INTO event_store_events_in_streams (stream, position, event_id, created_at) VALUES ($1, $2, $3, $4)", "Stream",
          [ stream, position, event["event_id"], event["created_at"] ]
        )
      end
      Rails.configuration.event_store.read.stream(stream).to_a
    end
  end

  # The command each event records, as the aggregate takes it. Kind changes a
  # declaration, withdrawal or move made belong to that command.
  def command_for(event)
    d = event.data
    return if d[:changed_back_id]

    case event
    when OrgGraph::Events::UnitCreated
      -> { create_unit(d[:unit_id], d[:name], level_id: d[:level_id], parent_id: d[:parent_id], effective_on: d[:effective_on],
                       provider: d[:provider] || OrgGraph::StructureAggregate::ESPALIA, external_ref: d[:external_ref]) }
    when OrgGraph::Events::UnitMoved
      -> { move_unit(d[:unit_id], d[:parent_id], effective_on: d[:effective_on], conversion: d[:conversion],
                                                   provider: d[:provider] || OrgGraph::StructureAggregate::ESPALIA) }
    when OrgGraph::Events::UnitKindChanged
      -> { change_unit_kind(d[:unit_id], d[:level_id], effective_on: d[:effective_on],
                                                     provider: d[:provider] || OrgGraph::StructureAggregate::ESPALIA) }
    when OrgGraph::Events::TaxonomyDefined
      return unless d[:structure_unit_id]

      if d[:levels].any?
        if d[:previous_levels].blank?
          levels = d[:levels].map { it.slice(:level_id, :name, :parent_level_ids, :top) }
          -> { declare_structure(d[:structure_unit_id], levels:, conversion: d[:conversion], effective_on: d[:effective_on]) }
        end
      else
        -> { withdraw_structure(d[:structure_unit_id], conversion: d[:conversion], effective_on: d[:effective_on]) }
      end
    end
  end

  def conversion_batch(event)
    conversion = event.data[:conversion].presence or return
    ->(data) { data[:effective_on] == event.data[:effective_on] && conversion.key?(data[:previous_level_id]) }
  end

  def refusal(structure, &command)
    ActsAsTenant.with_tenant(@tenant) { dry_run(structure, &command) }
  end

  def dry_run(structure, &command)
    structure.instance_variable_set(:@dry_run, true)
    catch(:dry_run) { structure.instance_exec(&command) }
    nil
  rescue *OrgGraph::StructureAggregate::REFUSALS => e
    e.message
  ensure
    structure.remove_instance_variable(:@dry_run)
  end
end
