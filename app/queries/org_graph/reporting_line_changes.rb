# frozen_string_literal: true

# The reporting-line changes that changed who may change a unit's structure
# ([#537](https://github.com/espaliahq/espalia/issues/537)): a manager change for an owner of the unit or of a unit above it, or for
# anyone above such an owner, read as the Org Graph's history held it on the
# day the change took effect. An owner appointed after that day, or one whose
# ownership had ended, gives no entry; someone above an owner then, though not
# now, still does.
#
# Everything is read from {OrgFactPeriod} in one statement. Before the dated
# walk, it narrows the manager changes to people who were ever above anyone who
# ever owned the unit or a unit ever above it. That walk visits each unit and
# person once, so a bulk change elsewhere in the organisation costs only an
# index scan. The dated walks stop at a cycle and at {MAX_DEPTH} steps.
#
# A change is a new manager: a person's first recorded manager, or the same
# manager from another provider, is not one. It counts from when the Org Graph
# first learned it, since History re-learns a period whenever a later change
# ends it. History holds only ids, so a forgotten person's periods stay and
# their changes still count; the feed never names a forgotten owner.
class OrgGraph::ReportingLineChanges
  MAX_DEPTH = 64

  # @!attribute id [String] the manager period as first learned
  # @!attribute event_id [String] the event that recorded it
  # @!attribute person_id [String] whose manager changed
  # @!attribute owner_id [String] the owner whose line it changed
  # @!attribute effective_on [Date]
  # @!attribute learned_at [ActiveSupport::TimeWithZone]
  # @!attribute provider [String, nil]
  Change = Data.define(:id, :event_id, :person_id, :owner_id, :effective_on, :learned_at, :provider)

  # @param unit [OrgUnit]
  # @param after [Time, nil] learned strictly after this, when given
  # @param through [Time, nil] learned at or before this, when given
  def initialize(unit:, after: nil, through: nil)
    @unit = unit
    @after = after
    @through = through
  end

  # @return [Array<Change>] newest learned first, one per change and owner it reached
  def to_a
    @to_a ||= OrgFactPeriod.connection.select_all(sql).map do |row|
      Change.new(id: row["id"], event_id: row["event_id"], person_id: row["person_id"], owner_id: row["owner_id"],
                 effective_on: row["effective_on"].to_date, learned_at: row["learned_at"].in_time_zone,
                 provider: row["provider"])
    end
  end

  private

  def sql
    ActiveRecord::Base.sanitize_sql_array([ STATEMENT, { tenant: @unit.tenant_id, unit: @unit.id, after: @after, through: @through, depth: MAX_DEPTH } ])
  end

  # A period of a fact current now and in effect on `day`.
  IN_EFFECT = lambda do |alias_name, day|
    "#{alias_name}.tenant_id = :tenant AND #{alias_name}.superseded_at IS NULL " \
      "AND #{alias_name}.effective_from <= #{day} AND (#{alias_name}.effective_to IS NULL OR #{alias_name}.effective_to > #{day})"
  end
  private_constant :IN_EFFECT

  STATEMENT = <<~SQL.freeze
    WITH RECURSIVE
    ever_above(unit_id) AS (
      SELECT CAST(:unit AS uuid)
      UNION
      SELECT CAST(p.value ->> 'parent_id' AS uuid)
      FROM ever_above a
      JOIN org_fact_periods p ON p.tenant_id = :tenant AND p.superseded_at IS NULL
        AND p.subject_type = 'unit' AND p.subject_id = a.unit_id AND p.fact = 'parent'
      WHERE p.value ->> 'parent_id' IS NOT NULL
    ),
    ever_line(person_id) AS (
      SELECT CAST(o.key AS uuid)
      FROM org_fact_periods o
      WHERE o.tenant_id = :tenant AND o.superseded_at IS NULL AND o.subject_type = 'unit' AND o.fact = 'owner'
        AND o.value ->> 'owner' = 'true' AND o.subject_id IN (SELECT unit_id FROM ever_above)
      UNION
      SELECT CAST(m.value ->> 'manager_id' AS uuid)
      FROM ever_line l
      JOIN org_fact_periods m ON m.tenant_id = :tenant AND m.superseded_at IS NULL
        AND m.subject_type = 'person' AND m.subject_id = l.person_id AND m.fact = 'manager'
      WHERE m.value ->> 'manager_id' IS NOT NULL
    ),
    changes AS (
      SELECT first.id, c.event_id, c.subject_id, c.effective_from, first.learned_at, c.provider
      FROM org_fact_periods c
      JOIN org_fact_periods first ON first.tenant_id = :tenant AND first.learned_by_event_id = c.event_id
        AND first.event_id = c.event_id AND first.subject_type = 'person' AND first.subject_id = c.subject_id
        AND first.fact = 'manager' AND first.effective_from = c.effective_from
      CROSS JOIN LATERAL (
        SELECT b.value FROM org_fact_periods b
        WHERE b.tenant_id = :tenant AND b.superseded_at IS NULL AND b.subject_type = 'person'
          AND b.subject_id = c.subject_id AND b.fact = 'manager' AND b.effective_from < c.effective_from
        ORDER BY b.effective_from DESC LIMIT 1
      ) before
      WHERE c.tenant_id = :tenant AND c.superseded_at IS NULL AND c.subject_type = 'person' AND c.fact = 'manager'
        AND c.subject_id IN (SELECT person_id FROM ever_line)
        AND before.value ->> 'manager_id' IS DISTINCT FROM c.value ->> 'manager_id'
        AND (CAST(:after AS timestamp) IS NULL OR first.learned_at > :after)
        AND (CAST(:through AS timestamp) IS NULL OR first.learned_at <= :through)
    ),
    above(day, unit_id, path) AS (
      SELECT DISTINCT effective_from, CAST(:unit AS uuid), ARRAY[CAST(:unit AS uuid)] FROM changes
      UNION ALL
      SELECT a.day, CAST(p.value ->> 'parent_id' AS uuid), a.path || CAST(p.value ->> 'parent_id' AS uuid)
      FROM above a
      JOIN org_fact_periods p ON #{IN_EFFECT.call('p', 'a.day')}
        AND p.subject_type = 'unit' AND p.subject_id = a.unit_id AND p.fact = 'parent'
      WHERE p.value ->> 'parent_id' IS NOT NULL
        AND NOT CAST(p.value ->> 'parent_id' AS uuid) = ANY(a.path) AND cardinality(a.path) < :depth
    ),
    owners(day, owner_id) AS (
      SELECT DISTINCT a.day, CAST(o.key AS uuid)
      FROM above a
      JOIN org_fact_periods o ON #{IN_EFFECT.call('o', 'a.day')}
        AND o.subject_type = 'unit' AND o.subject_id = a.unit_id AND o.fact = 'owner' AND o.value ->> 'owner' = 'true'
      WHERE NOT EXISTS (
          SELECT 1 FROM org_fact_periods s WHERE #{IN_EFFECT.call('s', 'a.day')}
            AND s.subject_type = 'unit' AND s.subject_id = a.unit_id AND s.fact = 'status' AND s.value ->> 'status' = 'retired'
        )
        AND NOT EXISTS (
          SELECT 1 FROM org_fact_periods e WHERE #{IN_EFFECT.call('e', 'a.day')}
            AND e.subject_type = 'person' AND e.subject_id = CAST(o.key AS uuid) AND e.fact = 'employment_status'
            AND e.value ->> 'employment_status' = 'left'
        )
    ),
    line(day, owner_id, person_id, path) AS (
      SELECT day, owner_id, owner_id, ARRAY[owner_id] FROM owners
      UNION ALL
      SELECT l.day, l.owner_id, CAST(m.value ->> 'manager_id' AS uuid), l.path || CAST(m.value ->> 'manager_id' AS uuid)
      FROM line l
      JOIN org_fact_periods m ON #{IN_EFFECT.call('m', 'l.day')}
        AND m.subject_type = 'person' AND m.subject_id = l.person_id AND m.fact = 'manager'
      WHERE m.value ->> 'manager_id' IS NOT NULL
        AND NOT CAST(m.value ->> 'manager_id' AS uuid) = ANY(l.path) AND cardinality(l.path) < :depth
    )
    SELECT DISTINCT c.id, c.event_id, c.subject_id AS person_id, l.owner_id, c.effective_from AS effective_on,
           c.learned_at, c.provider
    FROM changes c
    JOIN line l ON l.day = c.effective_from AND l.person_id = c.subject_id
    ORDER BY c.learned_at DESC, c.id, l.owner_id
  SQL
  private_constant :STATEMENT
end
