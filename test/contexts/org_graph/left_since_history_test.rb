# frozen_string_literal: true

require "test_helper"

# The change back's own fold of a person's leavings and returns, held against
# the history over seeded sequences of status changes. Safety: every day the
# history holds the person as not employed, the change back treats as away.
# Exactness: it treats no other day as away, apart from the pinned cases.
class OrgGraph::LeftSinceHistoryTest < ActiveSupport::TestCase
  SEED = 782
  SEQUENCES = 300
  ENDS = (-3..13)

  setup do
    @tenant = create(:tenant)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @handler = OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @base = Date.current - 6
  end

  should "treat as away every day the history holds someone as not employed, and no other day outside the pins" do
    random = Random.new(SEED)
    unsafe = []
    inexact = []
    SEQUENCES.times do
      person, steps = generate(random)
      statuses = as_tenant { OrgGraph::Repository.new.employment_statuses(person.id) }
      away = away_days(person)
      ENDS.each do |offset|
        ended_on = @base + offset
        refused = as_tenant { @handler.send(:left_since?, Ending.new(ended_on, person.id)) }
        history = away.call(ended_on + 1)
        unsafe << report(steps, ended_on) if history && !refused
        inexact << report(steps, ended_on) if refused && !history && !pinned?(statuses, ended_on)
      end
    end

    assert_empty unsafe.uniq, "Changed back across a day the history holds as away:\n#{unsafe.uniq.first(5).join("\n")}"
    assert_empty inexact.uniq, "Refused with no day away in the history:\n#{inexact.uniq.first(5).join("\n")}"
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
    when "start" then OrgGraph::Repository.new.with_person(person.id) { it.change_start_date(on, provider: "espalia") }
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

  # Refusals with no day away in the history that are known and filed.
  def pinned?(statuses, ended_on)
    sticky_start?(statuses, ended_on) || backdated_leaving?(statuses) || repeated_return?(statuses)
  end

  # A start corrected later than the day after the end refuses even once corrected back, by design (#784).
  def sticky_start?(statuses, ended_on)
    status = nil
    statuses.any? do |to, on|
      next status = to unless to == "started"

      status == "employed" && on && on > ended_on + 1
    end
  end

  # A backdated leaving replaces a later absence in the history, but the fold keeps it (#842).
  def backdated_leaving?(statuses)
    leavings = statuses.filter_map { |to, on| on if to == "left" }
    leavings.each_cons(2).any? { |earlier, later| later < earlier }
  end

  # PLACEHOLDER: link the repeated-return issue once filed. A return after a return moves the return in the
  # aggregate while the history keeps both, so the fold takes the later of the two.
  def repeated_return?(statuses)
    statuses.reject { |to, _| to == "started" }.each_cons(2).any? { |(a, _), (b, _)| a == "employed" && b == "employed" }
  end

  def report(steps, ended_on) = "ended #{ended_on.iso8601}: #{steps.join(", ")}"

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
