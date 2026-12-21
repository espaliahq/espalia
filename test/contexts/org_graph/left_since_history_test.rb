# frozen_string_literal: true

require "test_helper"

# The change back's reading of a person's days away, held against the rows the
# history projects, over seeded sequences of status changes. Safety: every day the
# history holds the person as not employed, the change back treats as away.
# Exactness: it treats no other day as away.
class OrgGraph::LeftSinceHistoryTest < ActiveSupport::TestCase
  SEED = 782
  SEQUENCES = 300
  PUBLIC_SEQUENCES = 50
  ENDS = (-3..13)
  AWAY = /isn't known to have been employed on every day since/

  setup do
    @tenant = create(:tenant)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @handler = OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @base = Date.current - 6
  end

  should "treat as away every day the history holds someone as not employed, and no other day" do
    random = Random.new(SEED)
    unsafe = []
    inexact = []
    apart = []
    SEQUENCES.times do
      person, steps = generate(random)
      apart << steps.join(", ") unless as_tenant { OrgGraph::Repository.new.employment_timeline(person.id) } == projected(person)
      away = away_days(person)
      ENDS.each do |offset|
        ended_on = @base + offset
        refused = as_tenant { @handler.send(:absence_since?, Ending.new(ended_on, person.id)) }
        history = away.call(ended_on + 1)
        unsafe << report(steps, ended_on) if history && !refused
        inexact << report(steps, ended_on) if refused && !history
      end
    end

    assert_empty apart, "Folded in memory unlike the projection:\n#{apart.first(5).join("\n")}"
    assert_empty unsafe.uniq, "Changed back across a day the history holds as away:\n#{unsafe.uniq.first(5).join("\n")}"
    assert_empty inexact.uniq, "Refused with no day away in the history:\n#{inexact.uniq.first(5).join("\n")}"
  end

  should "fold a person's status in memory without reading or writing the database" do
    random = Random.new(SEED)
    20.times do
      person, steps = generate(random)
      events = as_tenant do
        Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
             .of_type(OrgGraph::Repository.const_get(:STATUS_EVENTS)).to_a
      end
      queries = []
      counting = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
      folded = ActiveSupport::Notifications.subscribed(counting, "sql.active_record") do
        OrgGraph::Projections::History.employment_status(events)
      end

      assert_empty queries, steps.join(", ")
      assert_equal projected(person), folded, steps.join(", ")
    end
  end

  should "refuse a retirement's change back through the page when the history holds a member away after it" do
    admin = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    structure = OrgGraph::StructureCommandHandler.new(actor: admin)
    level_id = SecureRandom.uuid_v7
    as_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_level(level_id, "Team", effective_on: @base - 10) }
    random = Random.new(SEED)
    unsafe = []
    inexact = []
    judged = 0
    outcomes = Set.new
    PUBLIC_SEQUENCES.times do |index|
      retired_on = @base + random.rand(1..13)
      unit_id = SecureRandom.uuid_v7
      person, steps = generate(random) do |member|
        structure.create_unit(unit_id, "Team #{index}", level_id:, effective_on: @base - 10)
        @people.set_membership(member.id, unit_id, provider: "espalia", effective_on: @base.iso8601, allocation: 1.0)
        structure.retire_unit(unit_id, effective_on: retired_on)
      end
      cause_id = as_tenant { OrgUnitActivity.find_by!(event_type: "UnitRetired", unit_id:).cause_id }
      next unless as_tenant { OrgUnitActivity.exists?(cause_id:, event_type: "MembershipEnded", person_id: person.id) }

      judged += 1
      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin).group_refusal(cause_id) }
      history = away_days(person).call(retired_on + 1)
      outcomes << history
      unsafe << report(steps, retired_on) if history && !refusal&.match?(AWAY)
      inexact << "#{report(steps, retired_on)}: #{refusal}" if !history && refusal&.match?(AWAY)
    end

    assert_equal [ PUBLIC_SEQUENCES, Set[true, false] ], [ judged, outcomes ]
    assert_empty unsafe, "Offered a change back across a day the history holds as away:\n#{unsafe.first(5).join("\n")}"
    assert_empty inexact, "Refused as away with no day away in the history:\n#{inexact.first(5).join("\n")}"
  end

  private

  Ending = Struct.new(:effective_on, :person_id)

  def generate(random)
    person = as_tenant { create(:person, tenant: @tenant) }
    status = random.rand < 0.5 ? "employed" : "pending"
    started_on = status == "employed" && random.rand < 0.6 ? day(random) : nil
    steps = [ "record #{status} on #{@base.iso8601}#{" starting #{started_on.iso8601}" if started_on}" ]
    as_tenant do
      @people.record_person(person.id, provider: "espalia", effective_on: @base.iso8601, employment_status: status,
                                       started_on: started_on&.iso8601)
      yield person if block_given?
      random.rand(2..7).times do
        kind = %w[start join leave return return leave].sample(random:)
        on = day(random)
        steps << "#{kind} #{on.iso8601}#{" (refused)" unless apply(person, kind, on)}"
      end
    end
    [ person, steps ]
  end

  def apply(person, kind, on)
    case kind
    when "start" then OrgGraph::Repository.new.with_person(person.id) { it.change_start_date(on, provider: "espalia", today: on) }
    when "join" then @people.join(person.id, provider: "espalia", effective_on: on.iso8601)
    when "leave" then @people.leave(person.id, provider: "espalia", effective_on: on.iso8601)
    when "return" then @people.return_to_work(person.id, provider: "espalia", effective_on: on.iso8601)
    end
    true
  rescue RuntimeError
    false
  end

  def day(random) = @base + random.rand(-4..12)

  # Whether the history holds the person as anything but employed on any day from `from` on.
  def away_days(person)
    rows = as_tenant do
      OrgFactPeriod.current.where(subject_type: OrgGraph::Projections::History::PERSON, subject_id: person.id,
                                  fact: "employment_status").order(:effective_from).to_a
    end
    lambda do |from|
      employed = rows.select { it.value&.dig("employment_status") == "employed" }
      next true unless rows.last && rows.last.effective_to.nil? && employed.include?(rows.last)

      covered = from
      employed.each do |row|
        next if row.effective_to && row.effective_to <= covered
        return true if row.effective_from > covered

        covered = row.effective_to || (return false)
      end
      true
    end
  end

  def projected(person)
    as_tenant do
      OrgFactPeriod.current.where(subject_type: OrgGraph::Projections::History::PERSON, subject_id: person.id,
                                  fact: "employment_status").order(:effective_from)
                   .map { [ it.effective_from, it.value&.dig("employment_status") ] }
    end
  end

  def report(steps, ended_on) = "ended #{ended_on.iso8601}: #{steps.join(", ")}"

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
