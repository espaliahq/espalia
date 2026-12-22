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
  # Espalia, by hand or from a plan, with the date it was moved from. Read
  # from History: the change that wrote the current leaving also ended a
  # leaving that began later. A left period begins the day after the leaving.
  #
  # @param person_ids [Array<String>]
  # @return [Hash{String => Date}] person_id => the leaving date before the move
  def self.moved_earlier(person_ids)
    return {} if person_ids.empty?

    OrgFactPeriod.current.left.where(subject_id: person_ids, provider: OrgGraph::StructureAggregate::ESPALIA)
                 .joins(<<~SQL.squish)
                   JOIN org_fact_periods replaced ON replaced.tenant_id = org_fact_periods.tenant_id
                     AND replaced.subject_type = org_fact_periods.subject_type
                     AND replaced.subject_id = org_fact_periods.subject_id
                     AND replaced.fact = org_fact_periods.fact
                     AND replaced.superseded_by_event_id = org_fact_periods.event_id
                     AND replaced.value ->> 'employment_status' = 'left'
                     AND replaced.effective_from > org_fact_periods.effective_from
                 SQL
                 .group(:subject_id).pluck(:subject_id, Arel.sql("MAX(replaced.effective_from)"))
                 .to_h { |person_id, from| [ person_id, from - 1 ] }
  end
end
