# frozen_string_literal: true

# Mirrors the structure levels an HRIS provides from what each person's record
# holds for the level's field (story 6.7).
#
# For each mirrored level, top first:
#
# - **Units.** Each value someone holds is a unit, created at the level and
#   keyed by "<field>/<value key>". A list item's new name renames its unit.
#   A list item that is archived or gone retires its unit, and so does a text
#   value nobody holds any more. {OrgGraph::SyncHandlers::RetiredUnitMemberships}
#   ends what a retired unit still holds.
# - **Memberships.** A value sets or moves the person's membership at the
#   level; a value sent blank ends it; a record that withholds the field
#   changes nothing for that person. A person Espalia holds a membership
#   for at the level is left alone.
# - **Parents.** A unit sits under the unit at the level its kind lists as a
#   parent (at most one, which the HRIS also provides) that all its people with
#   a value there share. A unit whose people disagree keeps its
#   parent, or is created with none, and is listed in the result's
#   :split_units. A parent changes only when two syncs in a row read the same
#   one ({HrisUnitParentProposal}). A new unit takes the parent read when it
#   is created.
# - **Structures.** A parent read inside a unit's own structure (#494) is
#   never written there, since the HRIS's types belong to the top structure.
#   A new unit is created with no parent, an existing one keeps its own, and
#   both are listed in the result's :units_in_structures with the structure,
#   and kept as {HrisSyncIssue}s until a sync no longer reads it.
#
# Retirements and ended memberships each have their own brake, as
# {Hris::BaseAdapter::ABSENCE_BRAKE} has for people: over it, none of that
# kind is written and the result says why. A retiring unit's members count
# as ended memberships.
#
# Every unit-level change and every person's membership change is its own
# cause, written by SYSTEM with the HRIS as provider, dated the sync's day.
# A unit's own writes share one learning time, and so do the people one unit
# gains, or loses, in a sync; a new unit can be read for a moment before its
# people join it.
#
class Hris::LevelMirror
  # @param provider [String]
  # @return [Array<OrgTaxonomyLevel>] the levels the provider supplies from a field, top first
  def self.levels(provider)
    OrgTaxonomyLevel.top_structure.where(provider: provider).where.not(provider_field: nil).to_a
  end

  # Drops the first readings of the levels' parents, for a sync that could not
  # read them, so the next two that can must agree before a unit moves.
  #
  # @param levels [Array<OrgTaxonomyLevel>]
  # @return [void]
  def self.forget_parent_readings(levels)
    HrisUnitParentProposal.where(unit_id: OrgUnit.where(level_id: levels.map(&:id))).destroy_all
  end

  # The same, for a sync a rebuild held back: the units a structure rebuild
  # is replaying can't be looked up, and a tenant's proposals all belong to
  # its one HRIS.
  #
  # @return [void]
  def self.forget_every_parent_reading
    HrisUnitParentProposal.delete_all
  end

  # @param provider [String] the HRIS, such as "hibob"
  # @param catalogue [Array<Hris::Field>] the HRIS's field catalogue
  # @param readings [Hash{Person => #field_value}] each current person's
  #   record, read through the provider's mapper; a leaver is left out
  # @param result [Hash] the sync's running tally
  # @param levels [Array<OrgTaxonomyLevel>] the levels to mirror, as {.levels} gives them
  # @param today [Date]
  # @param cause_id [String, nil] one cause for every write, as a handover
  #   writes; by default each change is its own
  # @param brake [Boolean] false for a handover, whose admin has confirmed
  #   what it ends
  # @param writing [#call] runs each Org Graph command, proposal and issue in
  #   its block and returns nil when the write was skipped, as
  #   {Hris::BaseAdapter#writing_as_began} does
  def initialize(provider:, catalogue:, readings:, result:, levels: self.class.levels(provider), today: Tenant.today,
                 cause_id: nil, brake: true, writing: ->(**, &write) { write.call })
    @provider = provider
    @levels = levels
    @fields = catalogue.index_by(&:id)
    @readings = readings
    @result = result
    @today = today
    @cause_id = cause_id
    @brake = brake
    @writing = writing
    @units = {}
  end

  # Plans from the units and members Espalia holds, so it refuses to start
  # while either list is rebuilt.
  #
  # @return [void]
  # @raise [ProjectionVersion::Rebuilding]
  def call
    return if @levels.empty?

    ProjectionVersion.unless_rebuilding(*PLANNED_FROM) { mirror }
  end

  PEOPLE_PER_GROUP = 20
  PLANNED_FROM = [ OrgGraph::Projections::Structure::PROJECTION_NAME, OrgGraph::Projections::Members::PROJECTION_NAME ].freeze

  private

  # Records an error the mirror rescued, with ids alone as its context.
  def report(error, **ids)
    Rails.error.report(error, handled: true, severity: :warning, context: { tenant_id: ActsAsTenant.current_tenant&.id, **ids }.compact)
  end

  def mirror
    taxonomy = OrgTaxonomyLevel.taxonomy
    plans = @levels.filter_map { |level| plan(level, taxonomy) }
    @plans = plans.index_by { it.level.id }
    @proposals = HrisUnitParentProposal.where(unit_id: OrgUnit.where(level_id: @levels.map(&:id))).index_by(&:unit_id)
    @parent_ids = OrgUnit.live.pluck(:id, :parent_id).to_h
    @declaring_ids = OrgTaxonomyLevel.where.not(structure_unit_id: nil).distinct.pluck(:structure_unit_id).to_set
    @read_parents = Set.new
    plans.each { |level_plan| mirror_units(level_plan) }
    forget_unread_parents
    record_structure_issues(plans)
    retiring = retiring_units(plans)
    retiring = [] unless write_memberships(plans, retiring)
    retire_units(plans, retiring)
  end

  LevelPlan = Struct.new(:level, :field, :above_id, :values, :held, :withheld, :live_keys, keyword_init: true)

  def plan(level, taxonomy)
    field = @fields[level.provider_field]
    unless field
      @result[:errors] << { error: "#{@provider} has no field #{level.provider_field} for the #{level.name} level, so it was not mirrored" }
      return
    end
    # A list whose items HiBob didn't send would read every value as archived.
    if field.list? && field.values.empty?
      @result[:errors] << { error: "#{@provider} sent no items for #{field.name}, so the #{level.name} level was not mirrored" }
      return
    end

    live_keys = field.list? ? field.values.to_h { [ it.id, it.name ] } : nil
    values = @readings.to_h { |person, mapper| [ person, mapper.field_value(field.id, kind: field.kind) ] }
    values.transform_values! { |value| value.value? && live_keys && !live_keys.key?(value.key) ? Hris::FieldValue.withheld : value }

    LevelPlan.new(level:, field:, above_id: taxonomy.kind(level.id)&.parent_ids&.first, values:,
                  held: values.values.select(&:value?).group_by(&:key), withheld: values.values.any? { !it.value? && !it.blank? }, live_keys:)
  end

  def mirror_units(level_plan)
    units = live_units(level_plan).index_by(&:external_ref)
    @units[level_plan.level.id] = units

    level_plan.held.each do |key, values|
      ref = reference(level_plan, key)
      name = level_plan.live_keys&.dig(key).presence || values.first.label.presence || key
      parent = parent_reading(level_plan, key)
      if (unit = units[ref]) && !commands?(level_plan, unit, name, parent)
        mirror_rows(unit, ref, parent)
        next
      end

      held_before = units.key?(ref)
      in_group(unit_id: unit&.id, level_id: level_plan.level.id, listed_as: { unit: ref }, undo: -> { units.delete(ref) unless held_before }) do
        if unit
          rename(unit, name) if level_plan.field.list?
          placed, in_structure = outside_structures(unit.id, unit.name, parent)
          reparent(unit, placed)
        else
          unit_id = SecureRandom.uuid_v7
          placed, in_structure = outside_structures(unit_id, name, parent)
          created = create(level_plan, unit_id, ref, name, placed)
          created ? units[ref] = created : in_structure = nil
        end
        @result[:units_in_structures] << in_structure if in_structure
      rescue ActiveRecord::TransactionRollbackError
        raise
      rescue => e
        report(e, unit_id: unit&.id || unit_id)
        @result[:errors] << { unit: ref, error: e.message }
      end
    end
    rename_unheld(level_plan, units) if level_plan.field.list?
  end

  # A unit that is neither renamed nor moved writes no Org Graph event, so it
  # needs no moment and no group: only its parent reading, if any, is written.
  # It is decided from the same reads the group decides on.
  def commands?(level_plan, unit, name, parent)
    placed, = outside_structures(unit.id, unit.name, parent)
    (level_plan.field.list? && unit.name != name) || (placed.is_a?(String) && placed != unit.parent_id && @proposals[unit.id]&.parent_id == placed)
  end

  def mirror_rows(unit, ref, parent)
    placed, in_structure = outside_structures(unit.id, unit.name, parent)
    reparent(unit, placed)
    @result[:units_in_structures] << in_structure if in_structure
  rescue => e
    @read_parents.delete(unit.id)
    report(e, unit_id: unit.id)
    @result[:errors] << { unit: ref, error: e.message }
  end

  # A list item can be renamed while nobody holds it; its unit stays, so it
  # takes the new name too.
  def rename_unheld(level_plan, units)
    units.each_value do |unit|
      key = unit.external_ref.delete_prefix("#{level_plan.field.id}/")
      next if level_plan.held.key?(key) || level_plan.live_keys[key].blank?

      rename(unit, level_plan.live_keys[key])
    rescue => e
      report(e, unit_id: unit.id)
      @result[:errors] << { unit: unit.external_ref, error: e.message }
    end
  end

  # @return [String, nil, :split] the one parent the unit's people share, nil
  #   when none of them has a value for the HRIS type its kind may sit under
  #   or that type isn't mirrored, :split when they differ
  def parent_reading(level_plan, key)
    above_plan = @plans[level_plan.above_id]
    return unless above_plan

    above = @units.fetch(above_plan.level.id)
    parents = level_plan.values.filter_map do |person, value|
      next unless value.value? && value.key == key

      above_value = above_plan.values[person]
      above[reference(above_plan, above_value.key)]&.id if above_value.value?
    end.uniq
    parents.many? ? :split : parents.first
  end

  # @return [Array(String, nil, :split), Hash, nil] the reading, or nil in
  #   place of a parent inside a declared structure, with the issue to list
  #   once the unit is written
  def outside_structures(unit_id, name, parent)
    structure_unit_id = parent.is_a?(String) && structure_beneath(parent)
    return [ parent, nil ] unless structure_unit_id

    [ nil, { unit_id:, name:, parent_id: parent, structure_unit_id: } ]
  end

  def record_structure_issues(plans)
    writing_row do
      HrisSyncIssue.replace_in_structure(provider: @provider, unit_ids: OrgUnit.where(level_id: plans.map { it.level.id }).ids,
                                         reported: @result[:units_in_structures], today: @today)
    end
  end

  def structure_beneath(unit_id)
    unit_id = @parent_ids[unit_id] until unit_id.nil? || @declaring_ids.include?(unit_id)
    unit_id
  end

  def create(level_plan, unit_id, ref, name, parent)
    split = parent == :split
    parent = nil if split
    created = nil
    return unless written do
      structure.create_unit(unit_id, name, level_id: level_plan.level.id, parent_id: parent, provider: @provider,
                            external_ref: ref, effective_on: @today)
      created = OrgUnit.find(unit_id)
    end

    @result[:split_units] << { unit_id:, name: } if split
    @parent_ids[unit_id] = parent
    counted
    created
  end

  def rename(unit, name)
    return if unit.name == name

    written { structure.rename_unit(unit.id, name, provider: @provider, effective_on: @today) } and counted
  end

  def reparent(unit, parent)
    @read_parents << unit.id
    proposal = @proposals[unit.id]
    if parent.nil? || parent == unit.parent_id
      writing_row { proposal.destroy! } if proposal
    elsif parent == :split
      writing_row do
        proposal&.destroy!
        @result[:split_units] << { unit_id: unit.id, name: unit.name }
      end
    elsif proposal&.parent_id == parent
      # A save of another account since this run loaded its proposals forgot them, even once the account is back.
      forgotten = false
      return unless written { (forgotten = !HrisUnitParentProposal.exists?(id: proposal.id)) || structure.move_unit(unit.id, parent, provider: @provider, effective_on: @today) }
      return if forgotten

      @parent_ids[unit.id] = parent
      writing_row { proposal.destroy! }
      counted
    else
      writing_row { store_reading(unit, proposal, parent) }
    end
  end

  # A save of another account or a level's handback can delete the loaded
  # proposal mid-run. The structure lock, shared here and exclusive in a
  # group, keeps a handback wholly before this or wholly after.
  def store_reading(unit, proposal, parent)
    OrgGraph::Repository.new.lock_structure(shared: true)
    reading = { parent_id: parent, first_seen_on: @today, updated_at: Time.current }
    return if proposal && HrisUnitParentProposal.where(id: proposal.id).update_all(reading) == 1
    return unless OrgTaxonomyLevel.exists?(id: unit.level_id, provider: @provider, provider_field: @plans.fetch(unit.level_id).level.provider_field)

    HrisUnitParentProposal.insert({ id: SecureRandom.uuid_v7, tenant_id: ActsAsTenant.current_tenant.id, unit_id: unit.id, **reading },
                                  unique_by: %i[tenant_id unit_id])
  end

  # A proposal waits for the very next sync's reading; a sync that read no
  # parent for its unit, or skipped its level, breaks the run of two.
  def forget_unread_parents
    unread = @proposals.keys.reject { @read_parents.include?(it) }
    writing_row { unread.each { @proposals.delete(it).destroy! } } if unread.any?
  end

  # A retiring unit's remaining members are ended with it, so they count
  # against the brake too, and a tripped brake holds those retirements back.
  # Moves go first: one that fails leaves its person in the unit, to be
  # counted with the rest.
  #
  # @return [Boolean] false when the brake held the endings back
  def write_memberships(plans, retiring)
    changes = plans.flat_map { |level_plan| membership_changes(level_plan) }
    ends, others = changes.partition { |change| change[:action] == :end }
    held = OrgMembership.where(unit_id: OrgUnit.where(level_id: plans.map { it.level.id })).count
    written = in_batches(others, :to).flat_map do |unit_id, joining|
      in_group(unit_id:, people: true) { joining.select { write_membership(it) } } || []
    end

    leaving = (written + ends).filter_map { |change| [ change[:person].id, change[:from] ] if change[:from] }.to_set
    retired_with = OrgMembership.where(unit_id: retiring.map(&:id)).pluck(:person_id, :unit_id).count { !leaving.include?(it) }
    braked = braked?(ends.size + retired_with, held, "memberships would end", "no membership was ended and no unit retired")
    in_batches(ends, :from).each { |unit_id, leaving| in_group(unit_id:, people: true) { leaving.each { write_membership(it) } } } unless braked
    !braked
  end

  # Each person in a group takes three subtransactions, and Postgres caches
  # 64 per transaction before every snapshot slows, so a unit's people are
  # written PEOPLE_PER_GROUP at a time.
  #
  # @return [Array<Array(String, Array<Hash>)>] each unit's id with one batch of its changes
  def in_batches(changes, unit)
    changes.group_by { it[unit] }.flat_map { |unit_id, of_unit| of_unit.each_slice(PEOPLE_PER_GROUP).map { [ unit_id, it ] } }
  end

  def membership_changes(level_plan)
    units = @units.fetch(level_plan.level.id)
    current = OrgMembership.in_live_units.where(unit_id: OrgUnit.where(level_id: level_plan.level.id)).group_by(&:person_id)

    level_plan.values.filter_map do |person, value|
      memberships = current.fetch(person.id, [])
      next if memberships.any? { it.provider != @provider }

      membership = memberships.first
      if value.value?
        target = units[reference(level_plan, value.key)]
        next if target.nil? || membership&.unit_id == target.id

        membership ? { action: :move, person:, from: membership.unit_id, to: target.id } : { action: :set, person:, to: target.id }
      elsif value.blank? && membership
        { action: :end, person:, from: membership.unit_id }
      end
    end
  end

  def write_membership(change)
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: cause_id)
    person_id = change[:person].id
    return false unless written do
      case change[:action]
      when :set then people.set_membership(person_id, change[:to], provider: @provider, effective_on: @today)
      when :move then people.move_membership(person_id, change[:from], change[:to], effective_on: @today)
      when :end then people.end_membership(person_id, change[:from], provider: @provider, effective_on: @today)
      end
    end

    counted
    true
  rescue ActiveRecord::TransactionRollbackError
    raise
  rescue => e
    # A person's error can quote their own membership dates, so it is reported without its message.
    report(e.exception(""), person_id:)
    @result[:errors] << { person_id: person_id, error: e.message }
    false
  end

  def retiring_units(plans)
    plans.reverse.flat_map do |level_plan|
      @units.fetch(level_plan.level.id).values.reject { |unit| kept?(level_plan, unit) }
    end
  end

  def retire_units(plans, retiring)
    return if retiring.empty?

    live = plans.sum { |level_plan| @units.fetch(level_plan.level.id).size }
    return if braked?(retiring.size, live, "mirrored units would retire", "no unit was retired")

    retiring.each do |unit|
      written { structure.retire_unit(unit.id, provider: @provider, effective_on: @today) } and counted
    rescue => e
      report(e, unit_id: unit.id)
      @result[:errors] << { unit_id: unit.id, error: e.message }
    end
  end

  # A text value nobody is seen holding may still be held by someone whose
  # record withheld the field, so its unit stays until every record is read.
  # An empty response is a failed read, as it is for people.
  def kept?(level_plan, unit)
    prefix = "#{level_plan.field.id}/"
    return false unless unit.external_ref.start_with?(prefix)

    key = unit.external_ref.delete_prefix(prefix)
    level_plan.live_keys ? level_plan.live_keys.key?(key) : level_plan.held.key?(key) || level_plan.withheld || @readings.empty?
  end

  def braked?(count, of, what, outcome)
    return false unless @brake && Hris::BaseAdapter.over_brake?(count, of)

    @result[:errors] << { error: "#{count} of #{of} #{what}, more than #{(Hris::BaseAdapter::ABSENCE_BRAKE[:share] * 100).round}% " \
                                 "and #{Hris::BaseAdapter::ABSENCE_BRAKE[:people]}, so #{outcome}" }
    true
  end

  def live_units(level_plan)
    OrgUnit.live.where(level_id: level_plan.level.id, provider: @provider).to_a
  end

  def reference(level_plan, key) = "#{level_plan.field.id}/#{key}"

  def structure
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: cause_id)
  end

  def cause_id = @cause_id || SecureRandom.uuid_v7

  def counted = @result[:org_graph_events] += 1

  # One unit's own writes, or a batch of the people one unit gains or loses,
  # are learned at one time. Each statement in a group runs in a savepoint of its
  # own, so one that fails is rescued and the rest of its unit's writes still
  # stand. A failure that ends the group's transaction, such as a deadlock,
  # a lock that times out or a failed commit, undoes the whole group and what
  # it tallied, and is reported against its unit; the other groups go on.
  #
  # Locks go tenant, structure, people, as every other sync write takes
  # them: the account check takes the tenant first, so a save of another
  # account that then writes the structure can't deadlock with the group, and
  # a group begun after that save writes nothing, each of its writes counted
  # as skipped. A group of people holds the structure lock exclusively too:
  # its one time is read when the group starts, so a person write let in
  # beside it could be learned later yet land earlier.
  #
  # @param people [Boolean] whether the group writes only memberships
  # @param undo [Proc] puts back what the group set aside of its own
  # @param listed_as [Hash, nil] what names the group in the run's errors, in
  #   place of the ids it is reported with
  # @return [Object, nil] the block's value, nil when the group failed
  def in_group(people: false, undo: nil, listed_as: nil, **ids, &)
    tally = [ @result[:org_graph_events], @result[:split_units].size, @result[:units_in_structures].size, @parent_ids.dup, @read_parents.dup ]
    committed = false
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.current_transaction.after_commit { committed = true }
      @writing.call(skipped_as: :mirror_groups) { true }
      structure.at_one_moment(&)
    end
  rescue => e
    unless committed
      @result[:org_graph_events], split, inside, @parent_ids, @read_parents = tally
      @result[:split_units].pop(@result[:split_units].size - split)
      @result[:units_in_structures].pop(@result[:units_in_structures].size - inside)
      undo&.call
    end
    report(people ? e.exception("") : e, **ids)
    @result[:errors] << { **(listed_as || ids), error: people ? "This unit's people could not be written" : e.message }
    nil
  end

  # @return [Boolean] false when the sync skipped the write
  def written(&write) = !@writing.call { ActiveRecord::Base.transaction(requires_new: true) { write.call }; true }.nil?

  # A proposal or issue the mirror keeps, which a sync whose account changed
  # writes no more of either.
  def writing_row(&write) = @writing.call(skipped_as: :mirror_rows) { ActiveRecord::Base.transaction(requires_new: true, &write) }
end
