# frozen_string_literal: true

# Whether moving a unit beneath a parent takes it into another structure
# ([#510](https://github.com/espaliahq/espalia/issues/510)). It reads only the two units' live ancestors and which of them
# declare a structure, as {OrgGraph::UnitsOverview} does, and asks nothing
# about the caller's rights: the command checks those. A move dated into a
# structure that stood declared then and stands withdrawn today crosses too
# ([#988](https://github.com/espaliahq/espalia/issues/988)), though today's tree shows no structure there, but
# only for a caller who may change that structure: anyone else would learn of
# the withdrawal from the step.
class OrgGraph::StructureCrossing
  # @param unit [OrgUnit] a live unit
  # @param parent_id [String, nil] the new parent, nil for the top
  # @param on [String, nil] the move's date, nil for today
  # @param may_change [#call, nil] whether the caller may change the structure
  #   a unit id declares; nil reads a structure withdrawn since as no crossing
  def initialize(unit, parent_id, on: nil, may_change: nil)
    @unit = unit
    @may_change = may_change
    @parent_id = parent_id.presence
    @parent_id = @parent_id.downcase if @parent_id.is_a?(String)
    @on = on.presence
  end

  # @return [Boolean] false when the parent is not a live unit, or not even a
  #   UUID, so the move itself refuses it
  def crosses?
    return false if @parent_id && !(uuid?(@parent_id) && parents.key?(@parent_id))

    structure_left != structure_joined || joins_held_structure?
  end

  private

  # Only a past date can reach a structure withdrawn since, so only one reads the structure stream.
  def joins_held_structure?
    return false unless @may_change && @parent_id && @on && @on < Tenant.today.iso8601

    held, above = OrgGraph::Repository.new.load_structure.structures_held_across(@unit.id, @parent_id, @on)
    held.present? && held != structure_left && live?(held, above) && @may_change.call(held)
  rescue ArgumentError # not a date: the move refuses it
    false
  end

  # The step can't offer a move across a structure whose unit, or the one
  # above it, has gone, so such a move stays plain and the write names why.
  def live?(*unit_ids)
    unit_ids.compact!
    OrgUnit.where(id: unit_ids, tenant_id: @unit.tenant_id, retired_on: nil).count == unit_ids.size
  end

  def uuid?(id) = id.is_a?(String) && Operations::OrgGraph::UnitWrite::UUID_RE.match?(id)

  def structure_left = declaring_above(@unit.id)

  def structure_joined
    return unless @parent_id

    declaring.include?(@parent_id) ? @parent_id : declaring_above(@parent_id)
  end

  def declaring_above(unit_id)
    above = parents[unit_id]
    above = parents[above] until above.nil? || declaring.include?(above)
    above
  end

  def declaring
    @declaring ||= OrgTaxonomyLevel.where(structure_unit_id: parents.keys).distinct.pluck(:structure_unit_id).to_set
  end

  # Each live unit on either chain, to its live parent. A retired parent ends
  # the chain, as it does in the Units view. The recursive UNION stops at a
  # unit already seen.
  def parents
    @parents ||= begin
      sql = <<~SQL.squish
        WITH RECURSIVE chain AS (
          SELECT id, parent_id FROM org_units
          WHERE id IN (:ids) AND tenant_id = :tenant_id AND retired_on IS NULL
          UNION
          SELECT u.id, u.parent_id FROM org_units u
          INNER JOIN chain ON u.id = chain.parent_id
          WHERE u.tenant_id = :tenant_id AND u.retired_on IS NULL
        )
        SELECT id, parent_id FROM chain
      SQL
      rows = OrgUnit.connection.select_rows(
        OrgUnit.sanitize_sql_array([ sql, { ids: [ @unit.id, @parent_id ].compact, tenant_id: @unit.tenant_id } ])
      )
      links = rows.to_h
      links.transform_values { links.key?(it) ? it : nil }
    end
  end
end
