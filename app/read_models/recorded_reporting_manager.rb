# frozen_string_literal: true

# Projection read model recording who a person's reporting manager is, as a
# first-class fact on the PersonDevelopment stream.
#
# One row per (tenant, person, framework). Materialised from
# `ReportingManagerRecorded` events by
# {PersonDevelopment::Projections::AssessmentAuthority}.
#
# This is the **authoritative** source for "who may manager-rate" — both
# {AssessmentPolicy} and the PersonDevelopment aggregate read it. A person
# whose stream has never recorded a manager (manual / non-HRIS tenant, or
# pre-backfill) falls back to the live `Person.manager_id`; one recorded as
# having no manager has none ({.effective_manager_id_for}).
#
# @see PersonDevelopment::Projections::AssessmentAuthority
class RecordedReportingManager < ApplicationRecord
  SOURCES = %w[hris org_graph backfill].freeze

  acts_as_tenant :tenant

  belongs_to :tenant
  belongs_to :manager, class_name: "Person",
             foreign_key: :manager_id, inverse_of: false, optional: true

  validates :person_id, presence: true
  validates :framework_id, presence: true
  validates :manager_id, presence: true
  validates :source, presence: true, inclusion: { in: SOURCES }

  scope :for_person, ->(person_id) { where(person_id: person_id) }
  scope :for_framework, ->(framework_id) { where(framework_id: framework_id) }

  # The recorded reporting manager id for a (person, framework), or nil when
  # nothing has been recorded yet (manual tenant / pre-backfill).
  #
  # @param person_id [String]
  # @param framework_id [String]
  # @return [String, nil]
  def self.manager_id_for(person_id, framework_id)
    for_person(person_id).for_framework(framework_id).pick(:manager_id)
  end

  # Who holds the manager side of a person's assessment: the recorded
  # manager; nobody once the stream records "no manager"; the live org chart
  # only while nothing has ever been recorded.
  #
  # @param person_id [String]
  # @param framework_id [String]
  # @param tenant [Tenant] names the stream
  # @return [String, nil]
  def self.effective_manager_id_for(person_id, framework_id, tenant: ActsAsTenant.current_tenant)
    effective_manager_ids_for([ person_id ], framework_id, tenant:)[person_id]
  end

  # {.effective_manager_id_for} for many people in three queries, whatever
  # their number.
  #
  # @param person_ids [Array<String>]
  # @param framework_id [String]
  # @param tenant [Tenant] names the streams
  # @return [Hash{String => String, nil}] every given person id, nil for none
  def self.effective_manager_ids_for(person_ids, framework_id, tenant: ActsAsTenant.current_tenant)
    person_ids = person_ids.compact.uniq
    recorded = recorded_manager_ids_for(person_ids, framework_id, tenant:)
    never = person_ids - recorded.keys
    live = never.empty? ? {} : Person.where(id: never).pluck(:id, :manager_id).to_h
    person_ids.index_with { |id| recorded.fetch(id) { live[id] } }
  end

  # The manager each stream last recorded, for the people whose stream has
  # recorded one, in two queries: the rows, then the streams of those without
  # a row. The projection drops the row of a person recorded as having no
  # manager, and a rebuild drops them all for a while, so the stream answers
  # for both.
  #
  # @param person_ids [Array<String>]
  # @param framework_id [String]
  # @param tenant [Tenant] names the streams
  # @return [Hash{String => String, nil}] only people with a record; nil for "no manager"
  # @raise [ArgumentError] when there are people to look up and no tenant, as
  #   an empty answer would send every caller back to the live chart
  def self.recorded_manager_ids_for(person_ids, framework_id, tenant: ActsAsTenant.current_tenant)
    person_ids = person_ids.compact.uniq
    raise ArgumentError, "No tenant names the streams of the people to look up." if tenant.nil? && person_ids.any?

    rows = for_framework(framework_id).where(person_id: person_ids).pluck(:person_id, :manager_id).to_h
    rows.merge(latest_recorded(person_ids - rows.keys, framework_id, tenant))
  end

  # RES has no multi-stream read, so this reads its tables, as
  # {CalibrationSessions::SessionOutcomes.counts_for} does.
  def self.latest_recorded(person_ids, framework_id, tenant)
    return {} if person_ids.empty?

    by_stream = person_ids.index_by { |id| EventStreamNaming.person_development_stream(id, framework_id, tenant:) }
    sql = sanitize_sql_array([ <<~SQL, by_stream.keys, PersonDevelopment::Events::ReportingManagerRecorded.name ])
      SELECT DISTINCT ON (s.stream) s.stream, convert_from(e.data, 'UTF8')::jsonb ->> 'manager_id'
      FROM event_store_events_in_streams s
      JOIN event_store_events e ON e.event_id = s.event_id
      WHERE s.stream IN (?) AND e.event_type = ?
      ORDER BY s.stream, s.id DESC
    SQL
    connection.select_rows(sql).to_h { |stream, manager_id| [ by_stream[stream], manager_id ] }
  end
  private_class_method :latest_recorded
end
