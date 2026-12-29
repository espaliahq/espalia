# frozen_string_literal: true

# Handles commands for a tenant's Org Graph structure: its taxonomy, its
# units, and who provides each level and each kind of person fact.
#
# Loads {OrgGraph::StructureAggregate} through {OrgGraph::Repository}, which
# adds the tenant to every event's metadata. Arguments pass straight through
# to the aggregate, which documents them.
#
# Each handler names its actor and refuses what {OrgGraphPolicy} doesn't let
# that actor change. See {OrgGraph::Authorization}.
#
# Every command also takes `plan_id:` and `plan_change_id:`, the plan change
# it was applied from, and writes them on each event. See {OrgGraph::PlanReference}.
#
class OrgGraph::StructureCommandHandler
  include OrgGraph::Authorization

  # @param actor [AuthorizationContext, Object] who is acting, checked against
  #   {OrgGraphPolicy}, or {OrgGraph::Authorization::SYSTEM}, which is not
  # @param cause_id [String, nil] shared by every event this handler writes,
  #   as their correlation id: a plan's approval, say. Without one, events
  #   keep the request's.
  # @param repository [OrgGraph::Repository]
  # @raise [ArgumentError] without an actor
  def initialize(actor:, cause_id: nil, repository: OrgGraph::Repository.new)
    @actor = actor!(actor)
    @cause_id = cause_id
    @repository = repository
  end

  # The history and the structure record each kind, so every change to the
  # kinds waits for their rebuilds, as a provider change does.
  #
  # @see OrgGraph::StructureAggregate#define_taxonomy
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def define_taxonomy(levels, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_taxonomy!
    unless_kinds_rebuilding do
      with_structure(plan) do |structure|
        with_actor_reread do
          authorize_taxonomy!
          authorize_source! if structure.sets_a_level_source?(levels)
        end
        structure.define_taxonomy(levels, **attributed(options, :defined_by_id))
      end
    end
  end

  # @see OrgGraph::StructureAggregate#declare_structure
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def declare_structure(unit_id, **options)
    authorize_structure_of!(unit_id)
    unless_kinds_rebuilding do
      with_structure_of(unit_id, OrgGraph::PlanReference.new, grouped: true) { |structure| structure.declare_structure(unit_id, **attributed(options, :defined_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#withdraw_structure
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def withdraw_structure(unit_id, **options)
    authorize_structure_of!(unit_id)
    unless_kinds_rebuilding do
      with_structure_of(unit_id, OrgGraph::PlanReference.new, grouped: true) { |structure| structure.withdraw_structure(unit_id, **attributed(options, :withdrawn_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#change_declaration_back
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def change_declaration_back(unit_id, **options)
    authorize_structure_of!(unit_id)
    unless_kinds_rebuilding do
      with_structure_of(unit_id, OrgGraph::PlanReference.new, grouped: true) { |structure| structure.change_declaration_back(unit_id, **attributed(options, :withdrawn_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#change_withdrawal_back
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def change_withdrawal_back(unit_id, **options)
    authorize_structure_of!(unit_id)
    unless_kinds_rebuilding do
      with_structure_of(unit_id, OrgGraph::PlanReference.new, grouped: true) { |structure| structure.change_withdrawal_back(unit_id, **attributed(options, :defined_by_id)) }
    end
  end

  # Needs the right to place the unit beneath its parent, and to its own
  # structure when one comes back.
  #
  # @see OrgGraph::StructureAggregate#change_retirement_back
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def change_retirement_back(unit_id, **options)
    check = lambda do
      authorize_new_unit!((unit_for(unit_id) or raise "Unit not found").parent_id)
      authorize_structure_of!(unit_id) if options[:withdrawal_id]
    end
    unless_kinds_rebuilding do
      check.call
      with_structure_checked(OrgGraph::PlanReference.new, check, grouped: true) do |structure|
        structure.change_retirement_back(unit_id, **attributed(options, :reinstated_by_id))
      end
    end
  end

  # @see OrgGraph::StructureAggregate#add_level
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def add_level(level_id, name, **options)
    authorize_structure_of!(options[:structure_unit_id])
    unless_kinds_rebuilding do
      with_structure_of(options[:structure_unit_id], OrgGraph::PlanReference.new) { |structure| structure.add_level(level_id, name, **attributed(options, :defined_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#set_kind_parents
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def set_kind_parents(level_id, **options)
    authorize_structure_of!(options[:structure_unit_id])
    unless_kinds_rebuilding do
      with_structure_of(options[:structure_unit_id], OrgGraph::PlanReference.new) { |structure| structure.set_kind_parents(level_id, **attributed(options, :defined_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#remove_level
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def remove_level(level_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_structure_of!(options[:structure_unit_id])
    unless_kinds_rebuilding do
      with_structure_of(options[:structure_unit_id], plan) { |structure| structure.remove_level(level_id, **attributed(options, :defined_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#set_level_provider
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def set_level_provider(level_id, provider, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_source!
    unless_kinds_rebuilding do
      with_structure_checked(plan, -> { authorize_source! }) { |structure| structure.set_level_provider(level_id, provider, **attributed(options, :set_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#hand_over_level
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def hand_over_level(level_id, provider, **options)
    authorize_source!
    unless_kinds_rebuilding do
      with_structure_checked(OrgGraph::PlanReference.new, -> { authorize_source! }) { |structure| structure.hand_over_level(level_id, provider, **attributed(options, :set_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#hand_back_level
  # @raise [ProjectionVersion::Rebuilding] while the history or the structure is rebuilt
  def hand_back_level(level_id, **options)
    authorize_source!
    unless_kinds_rebuilding do
      with_structure_checked(OrgGraph::PlanReference.new, -> { authorize_source! }) { |structure| structure.hand_back_level(level_id, **attributed(options, :set_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#set_fact_provider
  def set_fact_provider(fact, provider, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_source!
    with_structure_checked(plan, -> { authorize_source! }) { |structure| structure.set_fact_provider(fact, provider, **attributed(options, :set_by_id)) }
  end

  # @see OrgGraph::StructureAggregate#claim_facts
  def claim_facts(facts, provider, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_source!
    claimed = []
    with_structure_checked(plan, -> { authorize_source! }) { |structure| claimed = structure.claim_facts(facts, provider, **attributed(options, :set_by_id)) }
    claimed
  end

  # @see OrgGraph::StructureAggregate#add_unit_owner
  def add_unit_owner(unit_id, person_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_unit!(unit_id)
    with_structure_checked(plan, -> { authorize_unit!(unit_id) }) { |structure| structure.add_unit_owner(unit_id, person_id, **attributed(options, :added_by_id)) }
  end

  # @see OrgGraph::StructureAggregate#remove_unit_owner
  def remove_unit_owner(unit_id, person_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_unit!(unit_id)
    with_structure_checked(plan, -> { authorize_unit!(unit_id) }) { |structure| structure.remove_unit_owner(unit_id, person_id, **attributed(options, :removed_by_id)) }
  end

  # @see OrgGraph::StructureAggregate#create_unit
  def create_unit(unit_id, name, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    return create_held_across(unit_id, name, plan, options) if options[:withdrawn_level_id]

    authorize_new_unit!(options[:parent_id])
    with_structure_checked(plan, -> { authorize_new_unit!(options[:parent_id]) }) { |structure| structure.create_unit(unit_id, name, **attributed(options, :created_by_id)) }
  end

  # @see OrgGraph::StructureAggregate#rename_unit
  def rename_unit(unit_id, name, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_unit!(unit_id)
    with_structure_checked(plan, -> { authorize_unit!(unit_id) }) { |structure| structure.rename_unit(unit_id, name, **attributed(options, :renamed_by_id)) }
  end

  # A move with a conversion also needs the right to change the structure it
  # leaves and the one it joins, and with a withdrawn conversion the structure
  # above the one it joins, checked under the structure's lock before anything
  # about the move is.
  #
  # @see OrgGraph::StructureAggregate#move_unit
  def move_unit(unit_id, parent_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_move_unit!(unit_id, parent_id)
    return move_across_structures(unit_id, parent_id, plan, options) unless options.values_at(:conversion, :withdrawn_conversion).all?(&:nil?)

    with_structure_checked(plan, -> { authorize_move_unit!(unit_id, parent_id) }) { |structure| structure.move_unit(unit_id, parent_id, **attributed(options, :moved_by_id)) }
  end

  # Needs the rights the move it changes back needed, checked the same way.
  #
  # @see OrgGraph::StructureAggregate#change_move_back
  def change_move_back(unit_id, parent_id, **options)
    authorize_move_unit!(unit_id, parent_id)
    with_structure(OrgGraph::PlanReference.new, grouped: true) do |structure|
      with_actor_reread do
        authorize_move_unit!(unit_id, parent_id) # implied by both structure rights; kept as defence
        authorize_move_across!(structure.structure_left_by(unit_id), structure.structure_joined_beneath(parent_id))
      end
      unless_kinds_rebuilding { structure.change_move_back(unit_id, parent_id, **attributed(options, :moved_by_id)) }
    end
  end

  # Needs the rights the held move needed: the structures it recorded leaving
  # and joining, the one above that it held across, and those either end sits
  # in today.
  #
  # @param held [Array<String, nil>] the structures the move recorded leaving and joining
  # @see OrgGraph::StructureAggregate#change_held_move_back
  def change_held_move_back(unit_id, parent_id, held:, **options)
    authorize_move_unit!(unit_id, parent_id)
    with_structure(OrgGraph::PlanReference.new, grouped: true) do |structure|
      with_actor_reread do
        authorize_move_unit!(unit_id, parent_id)
        joined = held.last
        above = options[:kinds].to_h.values.flatten.map { structure.structure_declared_above(joined, it[:effective_on]) } if joined
        authorize_move_across!(structure.structure_left_by(unit_id), structure.structure_joined_beneath(parent_id), *held, *above)
      end
      unless_kinds_rebuilding { structure.change_held_move_back(unit_id, parent_id, **attributed(options, :moved_by_id)) }
    end
  end

  # A creation held across a withdrawal needed the right to change both
  # structures, so changing it back does too.
  #
  # @see OrgGraph::StructureAggregate#change_held_creation_back
  def change_held_creation_back(unit_id, **options)
    held_across_id = Rails.configuration.event_store.read.event(options[:changed_back_id]).data[:structure_held_across_id]
    held = ->(structure) { [ held_across_id, structure.structure_declared_above(held_across_id, options[:effective_on]) ] }
    authorize_unit!(unit_id)
    authorize_create_across!(*held.(@repository.load_structure))
    with_structure(OrgGraph::PlanReference.new, grouped: true) do |structure|
      with_actor_reread do
        authorize_unit!(unit_id)
        authorize_create_across!(*held.(structure))
      end
      unless_kinds_rebuilding { structure.change_held_creation_back(unit_id, **attributed(options, :retired_by_id)) }
    end
  end

  # @see OrgGraph::StructureAggregate#change_unit_kind
  def change_unit_kind(unit_id, level_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    authorize_unit_kind!(unit_id, @repository.load_structure.structure_left_by(unit_id))
    with_structure(plan) do |structure|
      with_actor_reread { authorize_unit_kind!(unit_id, structure.structure_left_by(unit_id)) }
      structure.change_unit_kind(unit_id, level_id, **attributed(options, :kind_changed_by_id))
    end
  end

  # Runs in one transaction with {OrgGraph::SyncHandlers::RetiredUnitMemberships},
  # since RES commits the retirement before its subscribers run.
  #
  # @see OrgGraph::StructureAggregate#retire_unit
  def retire_unit(unit_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    ActiveRecord::Base.transaction do
      authorize_unit!(unit_id)
      with_structure_checked(plan, -> { authorize_unit!(unit_id) }, one_moment: true) do |structure|
        unless_kinds_rebuilding_for(structure, [ unit_id ]) { structure.retire_unit(unit_id, **attributed(options, :retired_by_id)) }
      end
    end
  end

  # One transaction, as {#retire_unit}, when it retires the predecessors.
  #
  # @see OrgGraph::StructureAggregate#record_succession
  def record_succession(succession_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    ActiveRecord::Base.transaction do
      authorize_succession!([ options[:predecessor_ids], options[:successor_ids] ])
      with_structure_checked(plan, -> { authorize_succession!([ options[:predecessor_ids], options[:successor_ids] ]) }, one_moment: true) do |structure|
        retiring = options[:retire_predecessors] ? Array(options[:predecessor_ids]) : []
        unless_kinds_rebuilding_for(structure, retiring) { structure.record_succession(succession_id, **attributed(options, :stated_by_id)) }
      end
    end
  end

  # Applies a split, a merge or a replacement, as approving a plan does: moves
  # each person `placements` names to their successor, records the succession
  # and retires the predecessors, all in one transaction. A merge or a
  # replacement then moves every other member to its one successor; a split
  # ends their membership, as {OrgGraph::SyncHandlers::RetiredUnitMemberships}
  # does. Build the handler with the approval as its `cause_id:`, so every
  # event shares it.
  #
  # @param succession_id [String]
  # @param predecessor_ids [Array<String>]
  # @param successor_ids [Array<String>]
  # @param effective_on [Date, String]
  # @param placements [Hash{String => String}] person id => the successor
  #   they move to
  # @param options [Hash] other keywords accepted by
  #   {OrgGraph::StructureAggregate#record_succession}
  # @raise [ArgumentError] if a placement names a unit outside the successors,
  #   or a person who isn't a member of exactly one predecessor
  # @raise [ProjectionVersion::Rebuilding] while the member list is rebuilt,
  #   or the kinds are when a predecessor declares a structure
  def apply_succession(succession_id, predecessor_ids:, successor_ids:, effective_on:, placements: {}, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    options = attributed(options, :stated_by_id)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Members::PROJECTION_NAME) do # placement_moves reads it
      authorize_succession!([ predecessor_ids, successor_ids ])
      ActiveRecord::Base.transaction do
        @repository.lock_structure # before any person's, the order retire_unit takes them in
        with_actor_reread { authorize_succession!([ predecessor_ids, successor_ids ]) }
        @repository.one_moment do
          applied = OrgUnitSuccession.exists?(succession_id: succession_id.to_s.downcase)
          moves = placement_moves(placements, Array(predecessor_ids), Array(successor_ids), applied:)
          place(moves, effective_on, plan, moved_by_id: options[:stated_by_id])
          with_structure(plan) do |structure|
            unless_kinds_rebuilding_for(structure, Array(predecessor_ids)) do
              structure.record_succession(succession_id, predecessor_ids:, successor_ids:, effective_on:,
                                                         **options, retire_predecessors: true)
            end
          end
        end
      end
    end
  end

  # Locks the structure, then gives every write in the block one time, as
  # {#apply_succession} does for its own, so a command made of several can
  # never be seen half made.
  #
  # @yield the commands to run at one moment
  # @return [Object] the block's value
  def at_one_moment(&)
    ActiveRecord::Base.transaction do
      @repository.lock_structure
      @repository.one_moment(&)
    end
  end

  private

  def move_across_structures(unit_id, parent_id, plan, options)
    with_structure(plan, grouped: true) do |structure|
      with_actor_reread do
        authorize_move_unit!(unit_id, parent_id) # implied by both structure rights; kept as defence
        authorize_move_across!(structure.structure_left_by(unit_id), structure.structure_joined_beneath(parent_id),
                               *(options[:withdrawn_conversion] ? structure.structures_held_across(unit_id, parent_id, options[:effective_on]) : []))
      end
      unless_kinds_rebuilding { structure.move_unit(unit_id, parent_id, **attributed(options, :moved_by_id)) }
    end
  end

  # Checked before the lock and again under it, from the structures the
  # held-across reading finds each time.
  def create_held_across(unit_id, name, plan, options)
    parent_id, on = options.values_at(:parent_id, :effective_on)
    authorize_new_unit!(parent_id)
    authorize_create_across!(*@repository.load_structure.structures_held_beneath(parent_id, on))
    with_structure(plan, grouped: true) do |structure|
      with_actor_reread do
        authorize_new_unit!(parent_id)
        authorize_create_across!(*structure.structures_held_beneath(parent_id, on))
      end
      unless_kinds_rebuilding { structure.create_unit(unit_id, name, **attributed(options, :created_by_id)) }
    end
  end

  # The history records a provider change only when it changes the kind, so a
  # change that reached both the live subscriber and a replay would leave the
  # replay's older provider standing. The structure holds each kind's rules,
  # and places units by them, so a change mid-rebuild could be overtaken too.
  def unless_kinds_rebuilding(&)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::History::PROJECTION_NAME,
                                        OrgGraph::Projections::Structure::PROJECTION_NAME, &)
  end

  # Only a retirement that withdraws a structure changes the kinds. Guarding
  # every retirement would refuse the HRIS mirror's during a History rebuild,
  # which records each refusal as a sync error. The aggregate decides, since a
  # Structure rebuild empties the read model.
  def unless_kinds_rebuilding_for(structure, retiring_ids, &)
    declared = structure.declared_structures
    retiring_ids.any? { declared.key?(it.to_s.downcase) } ? unless_kinds_rebuilding(&) : yield
  end

  # Checks every placement before any is written. Once the succession is
  # recorded, someone already in their successor and in no predecessor was
  # placed when the plan was last applied.
  def placement_moves(placements, predecessor_ids, successor_ids, applied:)
    predecessor_ids, successor_ids = [ predecessor_ids, successor_ids ].map { |ids| ids.map { |id| id.to_s.downcase } }
    held = OrgMembership.where(person_id: placements.keys, unit_id: predecessor_ids + successor_ids)
                        .group_by(&:person_id)

    placements.filter_map do |person_id, successor_id|
      successor_id = successor_id.to_s.downcase
      raise ArgumentError, "A placement must name one of the successors" unless successor_ids.include?(successor_id)

      memberships = held.fetch(person_id.to_s.downcase, [])
      from = memberships.select { |membership| predecessor_ids.include?(membership.unit_id) }
      next if applied && from.empty? && memberships.any? { |membership| membership.unit_id == successor_id }
      raise ArgumentError, "Only a member of one predecessor can be placed" unless from.one?

      [ from.first, successor_id ]
    end
  end

  # As the system, since the succession's check already covers each move:
  # whoever may change every unit in it may move a member between them.
  def place(moves, effective_on, plan, moved_by_id:)
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: @cause_id, repository: @repository)
    moves.each do |membership, successor_id|
      on = OrgGraph::SyncHandlers::RetiredUnitMemberships.leaving_on(membership, on: effective_on, repository: @repository)
      people.move_membership(membership.person_id, membership.unit_id, successor_id,
                             effective_on: on, moved_by_id: moved_by_id, **plan.to_h)
    end
  end

  def with_structure_of(unit_id, plan, grouped: false, &)
    with_structure_checked(plan, -> { authorize_structure_of!(unit_id) }, grouped:, &)
  end

  # Runs the check again under the structure's lock, against the caller as
  # the database holds them now. So an owner removed while the command waited
  # is refused, and so is a caller deactivated, demoted or stripped of a grant.
  # The reread only reads, so it takes no lock of its own.
  def with_structure_checked(plan, check, grouped: false, one_moment: grouped)
    with_structure(plan, grouped:, one_moment:) do |structure|
      with_actor_reread(&check)
      yield structure
    end
  end

  # A change that converts units is `grouped`: it shares one cause with their
  # type changes even outside a request, so change back sees one change, and
  # one timestamp, so the history never shows it half made. A retirement takes
  # `one_moment` alone: its members' writes share its time, not a new cause.
  def with_structure(plan, grouped: false, one_moment: grouped, &block)
    cause_id = @cause_id
    cause_id ||= Rails.configuration.event_store.metadata[:correlation_id] || SecureRandom.uuid_v7 if grouped
    @repository.with_structure(plan:, cause_id:, one_moment:, &block)
  end
end
