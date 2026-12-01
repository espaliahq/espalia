# frozen_string_literal: true

# The reporting-line changes that changed who may change a unit's structure
# ([#537](https://github.com/espaliahq/espalia/issues/537)): a manager change for an owner of the unit or of a unit above it, or for
# anyone above such an owner, read as the Org Graph's history held it on the
# day the change took effect. An owner appointed after that day, or one whose
# ownership had ended, gives no entry; someone above an owner then, though not
# now, still does.
#
# Everything is read from {OrgFactPeriod}, usually in one statement. Before
# the dated walk, it narrows the manager changes to people who were ever above
# anyone who ever owned the unit or a unit ever above it. That walk visits
# each unit and person once, so a bulk change elsewhere in the organisation
# costs only an index scan. One pass over those people's manager periods finds
# each change, the manager before it and when it was first learned. The dated
# walk then runs once a day, not once a change: the units above, their owners
# and each owner's line as held that day, which a change reached when its
# person is on the line. So a reorganisation on one day is one walk. The first
# statement walks the days of the newest {limit} changes; another walks later
# days only for a reader who reads past them. A walk stops at a cycle and at
# {MAX_DEPTH} steps.
#
# A change is a new manager, or none where there was one: a person's first
# named manager, even after periods recorded with none, or the same manager
# from another provider, is not one. It counts from when the Org Graph first
# learned that manager from that date, by whichever event. History re-learns a
# period whenever a later change ends it, and a provider that takes over
# restates it. History holds only ids, so a forgotten person's periods stay and
# their changes still count; the feed never names a forgotten owner.
class OrgGraph::ReportingLineChanges
  MAX_DEPTH = 64

  # A period of a fact current now and in effect on `day`.
  IN_EFFECT = lambda do |alias_name, day|
    "#{alias_name}.tenant_id = :tenant AND #{alias_name}.superseded_at IS NULL " \
      "AND #{alias_name}.effective_from <= #{day} AND (#{alias_name}.effective_to IS NULL OR #{alias_name}.effective_to > #{day})"
  end
  private_constant :IN_EFFECT

  # The units above the unit, their owners and every owner's line, each as
  # held on every day in `days`: one walk a day, however many changes it took.
  LINES = <<~SQL.freeze
    above(day, unit_id, path) AS (
      SELECT day, CAST(:unit AS uuid), ARRAY[CAST(:unit AS uuid)] FROM days
      UNION ALL
      SELECT a.day, CAST(p.value ->> 'parent_id' AS uuid), a.path || CAST(p.value ->> 'parent_id' AS uuid)
      FROM above a
      JOIN org_fact_periods p ON #{IN_EFFECT.call('p', 'a.day')}
        AND p.subject_type = 'unit' AND p.subject_id = a.unit_id AND p.fact = 'parent' AND p.key = ''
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
            AND s.subject_type = 'unit' AND s.subject_id = a.unit_id AND s.fact = 'status' AND s.key = '' AND s.value ->> 'status' = 'retired'
        )
        AND NOT EXISTS (
          SELECT 1 FROM org_fact_periods e WHERE #{IN_EFFECT.call('e', 'a.day')}
            AND e.subject_type = 'person' AND e.subject_id = CAST(o.key AS uuid) AND e.fact = 'employment_status' AND e.key = ''
            AND e.value ->> 'employment_status' = 'left'
        )
    ),
    line(day, owner_id, person_id, path) AS (
      SELECT day, owner_id, owner_id, ARRAY[owner_id] FROM owners
      UNION ALL
      SELECT l.day, l.owner_id, CAST(m.value ->> 'manager_id' AS uuid), l.path || CAST(m.value ->> 'manager_id' AS uuid)
      FROM line l
      JOIN org_fact_periods m ON #{IN_EFFECT.call('m', 'l.day')}
        AND m.subject_type = 'person' AND m.subject_id = l.person_id AND m.fact = 'manager' AND m.key = ''
      WHERE m.value ->> 'manager_id' IS NOT NULL
        AND NOT CAST(m.value ->> 'manager_id' AS uuid) = ANY(l.path) AND cardinality(l.path) < :depth
    )
  SQL

  REACHED = "SELECT day, person_id, array_agg(DISTINCT owner_id ORDER BY owner_id) AS owner_ids FROM line GROUP BY day, person_id"

  # The days the first statement left unwalked, when its changes ran out
  # before the reader's page did.
  WALK = <<~SQL.freeze
    WITH RECURSIVE
    days(day) AS (SELECT unnest(CAST(:days AS date[]))),
    #{LINES}
    SELECT day, person_id, array_to_string(owner_ids, ',') AS owner_ids FROM (#{REACHED}) reached
  SQL
  private_constant :LINES, :REACHED, :WALK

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
    manager_periods AS (
      SELECT m.* FROM org_fact_periods m
      WHERE m.tenant_id = :tenant AND m.subject_type = 'person' AND m.fact = 'manager' AND m.key = ''
        AND m.subject_id IN (SELECT person_id FROM ever_line)
    ),
    first_learned AS (
      SELECT DISTINCT ON (subject_id, effective_from, value ->> 'manager_id')
        subject_id, effective_from, value ->> 'manager_id' AS manager_id, event_id, learned_at, provider
      FROM manager_periods
      ORDER BY subject_id, effective_from, value ->> 'manager_id', learned_at, id
    ),
    held AS (
      SELECT subject_id, effective_from, value ->> 'manager_id' AS manager_id,
        LAG(value ->> 'manager_id') OVER by_date AS manager_before,
        COALESCE(bool_or(value ->> 'manager_id' IS NOT NULL) OVER (by_date ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), false) AS had_named
      FROM manager_periods
      WHERE superseded_at IS NULL
      WINDOW by_date AS (PARTITION BY subject_id ORDER BY effective_from)
    ),
    changes AS (
      SELECT f.event_id, h.subject_id, h.effective_from, f.learned_at, f.provider,
        row_number() OVER (ORDER BY f.learned_at DESC, h.effective_from DESC, f.event_id, h.subject_id) AS position
      FROM held h
      JOIN first_learned f ON f.subject_id = h.subject_id AND f.effective_from = h.effective_from
        AND f.manager_id IS NOT DISTINCT FROM h.manager_id
      WHERE h.had_named AND h.manager_before IS DISTINCT FROM h.manager_id
    ),
    days(day) AS (SELECT DISTINCT effective_from FROM changes WHERE position <= :window),
    #{LINES},
    reached AS (#{REACHED})
    SELECT c.event_id, c.subject_id AS person_id, array_to_string(r.owner_ids, ',') AS owner_ids,
      c.effective_from AS effective_on, c.learned_at, c.provider, d.day IS NOT NULL AS walked
    FROM changes c
    LEFT JOIN days d ON d.day = c.effective_from
    LEFT JOIN reached r ON r.day = c.effective_from AND r.person_id = c.subject_id
    ORDER BY c.position
  SQL
  private_constant :STATEMENT

  # @!attribute event_id [String] the event that first recorded it, which
  #   names the change across History rebuilds
  # @!attribute person_id [String] whose manager changed
  # @!attribute owner_ids [Array<String>] the owners whose line it changed
  # @!attribute effective_on [Date]
  # @!attribute learned_at [ActiveSupport::TimeWithZone]
  # @!attribute provider [String, nil] who supplied the event that first recorded it
  Change = Data.define(:event_id, :person_id, :owner_ids, :effective_on, :learned_at, :provider)

  # @param unit [OrgUnit]
  # @param limit [Integer] the newest changes {#to_a} reads, and the changes
  #   whose days each statement walks
  # @param before_statement [#call, nil] called before each statement, so a
  #   caller can give each one what is left of a single time budget
  def initialize(unit:, limit:, before_statement: nil)
    @unit = unit
    @limit = limit
    @before_statement = before_statement
  end

  # @return [Array<Change>] the newest {limit} changes
  def to_a = @to_a ||= each.first(@limit)

  # Every change, newest learned first, then latest in effect, then by event
  # and person. The first statement walks the days of the newest {limit}
  # candidates; a day further down is walked, with the days of the next
  # {limit} candidates, only when the reader reads that far.
  #
  # @yieldparam change [Change]
  def each
    return enum_for(:each) unless block_given?

    rows = run(STATEMENT, window: @limit).to_a
    walked = rows.select { it["walked"] }.to_set { it["effective_on"] }
    reached = rows.filter_map { [ [ it["effective_on"], it["person_id"] ], it["owner_ids"] ] if it["owner_ids"] }.to_h
    rows.each_with_index do |row, index|
      unless walked.include?(row["effective_on"])
        days = rows[index, @limit].map { it["effective_on"] }.uniq - walked.to_a
        reached.merge!(walk(days))
        walked.merge(days)
      end
      owner_ids = reached[[ row["effective_on"], row["person_id"] ]]
      yield change(row, owner_ids) if owner_ids
    end
  end

  private

  def walk(days)
    run(WALK, days: "{#{days.join(',')}}").to_h { [ [ it["day"], it["person_id"] ], it["owner_ids"] ] }
  end

  def run(statement, **binds)
    @before_statement&.call
    OrgFactPeriod.connection.select_all(sql(statement, **binds))
  end

  def change(row, owner_ids)
    Change.new(event_id: row["event_id"], person_id: row["person_id"], owner_ids: owner_ids.split(","),
               effective_on: row["effective_on"].to_date, learned_at: row["learned_at"].in_time_zone,
               provider: row["provider"])
  end

  def sql(statement, **binds)
    ActiveRecord::Base.sanitize_sql_array([ statement, { tenant: @unit.tenant_id, unit: @unit.id, depth: MAX_DEPTH, **binds } ])
  end
end
