# frozen_string_literal: true

# A person who has left, and the day they left. Someone who returns has no row.
#
# Projected from the person streams by {OrgGraph::Projections::Leavers}, and
# nothing else writes it. The id derives from the person, so a rebuild keeps it.
#
class OrgLeaver < ApplicationRecord
  include DeterministicId
  deterministic_id_from :person_id

  acts_as_tenant :tenant

  belongs_to :tenant
  # Optional, so a projection never fails on a row it doesn't own.
  belongs_to :person, optional: true

  # The ids of the leavers whose retention period has ended, longest gone
  # first. Ids only, so nothing that lists them can show who they are. Empty
  # while the tenant keeps leavers for ever.
  #
  # @param tenant [Tenant]
  # @param on [Date]
  # @param retention_years [Integer, nil] the period already read, when the caller reports it
  # @return [Array<String>] person ids
  def self.due_to_be_forgotten(tenant, on: tenant.today, retention_years: TenantRetentionSetting.period(tenant))
    return [] unless retention_years

    where(tenant:, left_on: ..(on - retention_years.years)).order(:left_on, :person_id).pluck(:person_id)
  end

  # The leavers among these whose leaving date was last moved earlier in
  # Espalia, by hand or from a plan, with the date it was moved from. History
  # shows the change that wrote the open leaving, and the leavings it ended.
  # Each one's date comes from its event, by this projection's own rule, since
  # a period's start alone can't tell a dated leaving from one recorded
  # without a date. A move counts when an ended leaving was later than now.
  # A leaving that withdrew a return, while the row counts from the leaving
  # the return followed, counts too, from its own date.
  #
  # @param person_ids [Array<String>]
  # @return [Hash{String => Date}] person_id => the leaving date before the move
  # @raise [ProjectionVersion::Rebuilding] while History is being rebuilt
  def self.moved_earlier(person_ids)
    return {} if person_ids.empty?

    withdrawing = where(person_id: person_ids).where.not(withdrawing_left_on: nil).pluck(:person_id, :withdrawing_left_on).to_h
    replaced = ProjectionVersion.unless_rebuilding(OrgGraph::Projections::History::PROJECTION_NAME) do
      replaced_leavings(person_ids)
    end
    return withdrawing if replaced.empty?

    events = Rails.configuration.event_store.read.events(replaced.map(&:last).uniq).index_by(&:event_id)
    left_on = where(person_id: replaced.map(&:first)).pluck(:person_id, :left_on).to_h
    replaced.group_by(&:first).filter_map do |person_id, rows|
      from = rows.map { |_, event_id| leaving_date(events.fetch(event_id)) }.max
      [ person_id, from ] if left_on[person_id] && from > left_on[person_id]
    end.to_h.merge(withdrawing) { |_, moved, entered| [ moved, entered ].max }
  end

  # A leaving recorded without a date begins its period on that day, a dated
  # one the day after, so an ended leaving may begin on the same day as the
  # open one and still be a day later.
  #
  # @return [Array<Array(String, String)>] person_id and the event of each leaving the move ended
  def self.replaced_leavings(person_ids)
    OrgFactPeriod.current.left.where(subject_id: person_ids, provider: OrgGraph::StructureAggregate::ESPALIA,
                                     effective_to: nil)
                 .joins(<<~SQL.squish)
                   JOIN org_fact_periods replaced ON replaced.tenant_id = org_fact_periods.tenant_id
                     AND replaced.subject_type = org_fact_periods.subject_type
                     AND replaced.subject_id = org_fact_periods.subject_id
                     AND replaced.fact = org_fact_periods.fact
                     AND replaced.superseded_by_event_id = org_fact_periods.event_id
                     AND replaced.value ->> 'employment_status' = 'left'
                     AND replaced.effective_from >= org_fact_periods.effective_from
                 SQL
                 .pluck(:subject_id, "replaced.event_id")
  end
  private_class_method :replaced_leavings

  # @return [Date] the leaving date an event recorded, as {OrgGraph::Projections::Leavers} reads it
  def self.leaving_date(event)
    data = event.data
    on = event.is_a?(OrgGraph::Events::PersonRecorded) && data[:left_on] || data[:effective_on]
    on.is_a?(Date) ? on : Date.parse(on.to_s)
  end
  private_class_method :leaving_date
end
