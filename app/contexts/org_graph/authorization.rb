# frozen_string_literal: true

# Checks {OrgGraphPolicy} before an Org Graph command writes, and records the
# actor as the person who made the change.
#
# Every handler names its actor. A person's {AuthorizationContext} is checked
# against every command. {SYSTEM} is the system's own work: the HRIS sync, a
# retirement moving its members, a rake task. It is not checked, but it can't
# change a unit's own structure, which is always a person's call. A handler
# with no actor raises, so a path that forgets one fails instead of skipping
# the check.
module OrgGraph::Authorization
  # A refused command. The message says who may make the change. A caller who
  # can't open the Units view owns no unit and manages no one, so for them
  # {UNITS_REFUSAL} names only admins and editors. The web and the MCP
  # approval page show it to the caller verbatim, so it may name only what the
  # caller's own request named.
  class Refused < Pundit::NotAuthorizedError; end

  # {#checking_once} called without the structure's lock: a bug in the caller,
  # never a refusal, so no rescue of refusals shows it to anyone.
  class LockNotHeld < StandardError; end

  # The actor for writes nobody makes in person.
  SYSTEM = Object.new.tap { |system| system.define_singleton_method(:inspect) { "OrgGraph::Authorization::SYSTEM" } }.freeze

  # What a caller who can't open the Units view hears from any unit or
  # structure write. It names no unit, no person and no right, so it tells
  # them nothing about what they sent.
  UNITS_REFUSAL = "You can't make this change. A tenant admin or an Org Graph editor can."
  PEOPLE_FACTS_REFUSAL = "Only a tenant admin or an Org Graph editor can change people's facts"
  private_constant :PEOPLE_FACTS_REFUSAL

  # The refusal for a change to a structure, shared with the Operations that
  # check before they read anything about it.
  #
  # @param unit [OrgUnit, nil] the declaring unit, nil for the organisation's
  # @return [String]
  def self.structure_refusal(unit)
    return "Only a tenant admin or an Org Graph editor can change the organisation's structure" unless unit

    possessive = unit.name.end_with?("s") ? "#{unit.name}'" : "#{unit.name}'s"
    "You can change #{possessive} structure if you own #{unit.name} or a unit above it, " \
      "have such an owner below you in your reporting line, or are an Org Graph editor"
  end

  # Runs many commands with one check of the caller: they are reread once,
  # here, and one policy built from that reread answers every check. A right
  # taken away while the block runs isn't seen until it ends. Only a level
  # handover uses it: its caller must be an admin, and
  # it must already hold the structure's lock, in either mode. Removing an
  # owner takes that lock, so it waits for the block. Changing the admin role
  # or the editor grant takes the account grants' lock, and a manager change
  # the member's lock or none, so neither waits. A checking_once inside
  # another, or a {#reading} inside one, just yields.
  #
  # @yield the commands, run on this handler
  # @return [Object] the block's value
  # @raise [LockNotHeld] unless this transaction holds the structure's lock
  def checking_once
    return yield if system? || @checking_once
    raise LockNotHeld, "checking_once runs only inside the transaction that holds the structure's lock" unless
      ActiveRecord::Base.connection.transaction_open? && @repository.holds_structure_lock?

    outer = @reading_policy
    with_actor_reread do
      @checking_once, @reading_policy = true, OrgGraphPolicy.new(@actor, :org_graph)
      yield
    ensure
      @checking_once, @reading_policy = false, outer
    end
  end

  # The command's own check, for an Operation to run before it looks the
  # person up, so a caller without the right reads the same refusal whether
  # the id names someone, someone they can't see, or no one.
  #
  # @raise [Refused]
  def check_membership!(person_id, unit_id) = structure_read { authorize_membership!(person_id, unit_id) }

  # @see #check_membership!
  def check_move_membership!(person_id, from_unit_id, to_unit_id)
    structure_read { authorize_move_membership!(person_id, from_unit_id, to_unit_id) }
  end

  # @see #check_membership!
  def check_unit!(unit_id) = authorize_unit!(unit_id)

  # @see #check_membership!
  def check_succession!(unit_ids) = authorize_succession!(unit_ids)

  # @see #check_membership!
  def check_structure! = authorize_structure!

  # @see #check_membership!
  def check_new_unit!(parent_id) = authorize_new_unit!(parent_id)

  # The marking's own check, for an Operation to run once the caller holds
  # the right to change people's facts, so only they learn whether the id
  # names someone with admin access.
  #
  # @param person_id [String]
  # @raise [Refused]
  def check_marking!(person_id)
    authorize_structure!
    Person.find_by(id: person_id)&.then { authorize_marking!(it) }
  end

  private

  def actor!(actor)
    return actor if actor.equal?(SYSTEM) || actor.is_a?(AuthorizationContext)

    raise ArgumentError, "An Org Graph handler needs an actor: an AuthorizationContext, or " \
                         "OrgGraph::Authorization::SYSTEM for the system's own writes"
  end

  def system? = @actor.equal?(SYSTEM)

  def authorize_taxonomy!
    authorize!(:edit_taxonomy?) { OrgGraph::Authorization.structure_refusal(nil) }
  end

  # @param unit_id [String, nil] the declaring unit, nil for the organisation's
  def authorize_structure_of!(unit_id)
    return authorize_taxonomy! unless unit_id
    raise Refused, "The system cannot change a structure" if system?

    unit = unit_for(unit_id)
    authorize!(:edit_structure_of?, unit) { OrgGraph::Authorization.structure_refusal(unit) }
  end

  def authorize_structure!
    authorize!(:edit_structure?) { PEOPLE_FACTS_REFUSAL }
  end

  def authorize_source!
    authorize!(:choose_source?) { "Only a tenant admin can choose where a fact or a level comes from" }
  end

  def authorize_unit!(unit_id)
    return if system?

    unit = unit_for(unit_id)
    authorize!(:edit_unit?, unit) { "#{only_owners_of(unit)} can change #{unit_name(unit)}" }
  end

  # The refusal names only the unit retyped, never the unit whose structure
  # is in force there.
  #
  # @param unit_id [String] the unit retyped
  # @param structure_unit_id [String, nil] the declaring unit of the structure
  #   in force where it sits, nil for the organisation's
  def authorize_unit_kind!(unit_id, structure_unit_id)
    raise Refused, "The system cannot change a structure" if system? && structure_unit_id

    structure_unit = structure_unit_id && unit_for(structure_unit_id)
    authorize!(:change_unit_kind?, structure_unit) do
      name = unit_name(unit_for(unit_id))
      next "Only a tenant admin or an Org Graph editor can change #{name}'s type" unless structure_unit_id

      "You can change #{name}'s type if you own the unit whose structure it sits in or a unit above that, " \
        "have such an owner below you in your reporting line, or are an Org Graph editor"
    end
  end

  def authorize_new_unit!(parent_id)
    return if system?

    parent = parent_id && unit_for(parent_id)
    authorize!(:create_unit?, parent) { cannot_place_beneath(parent_id, parent) }
  end

  def authorize_move_unit!(unit_id, parent_id)
    return if system?

    unit = unit_for(unit_id)
    parent = parent_id && unit_for(parent_id)
    authorize!(:move_unit?, unit, parent) do |checked|
      next "#{only_owners_of(unit)} can move #{unit_name(unit)}" unless checked.edit_unit?(unit)

      cannot_place_beneath(parent_id, parent)
    end
  end

  # A move between structures changes the types of both, so it needs the
  # right to change each. The refusal names neither, so a caller learns
  # nothing about either structure. A unit is nil while a Structure rebuild
  # empties org_units, and the check runs before the rebuild guard, so the
  # policy must answer without it.
  #
  # @param from [String, nil] the structure the unit leaves, nil for the organisation's
  # @param into [String, nil] the structure it joins, nil for the organisation's
  # @param held [Array<String, nil>] any other structure it sits in on a day the move holds
  def authorize_move_across!(from, into, *held)
    authorize_structures!([ from, into, *held ], "You need the right to change both structures to move a unit between them")
  end

  # A unit created across a withdrawal takes a type of each structure it sits
  # in, so it needs the right to change both, as a move held across one does.
  #
  # @param held [Array<String, nil>] the structure withdrawn on a day the
  #   creation holds, and the one above it; none when it holds across none
  def authorize_create_across!(*held)
    return if held.empty?

    authorize_structures!(held, "You need the right to change both structures to create a unit across a withdrawal")
  end

  def authorize_succession!(unit_ids)
    return if system?

    units = unit_ids.flatten.compact.map { |unit_id| unit_for(unit_id) }
    authorize!(:record_succession?, units) do |checked|
      refused = units.find { |unit| !checked.edit_unit?(unit) }
      "#{only_owners_of(refused)} can name #{unit_name(refused)} in a succession"
    end
  end

  def authorize_marking!(person)
    authorize!(:mark_status?, person) { "Only a tenant admin can mark someone with admin access as left or returned" }
  end

  def authorize_membership!(person_id, unit_id)
    return if system?

    member = Person.find_by(id: person_id)
    unit = unit_for(unit_id)
    authorize!(:edit_membership?, member, unit) do |checked|
      "#{only_managers_of(member, checked)} or #{owners_of(unit)} can change this membership"
    end
  end

  def authorize_move_membership!(person_id, from_unit_id, to_unit_id)
    return if system?

    member = Person.find_by(id: person_id)
    from = unit_for(from_unit_id)
    to = unit_for(to_unit_id)
    authorize!(:move_membership?, member, from, to) do |checked|
      "#{only_managers_of(member, checked)} or someone with rights over both #{unit_name(from)} and " \
        "#{unit_name(to)} can move this membership"
    end
  end

  # The refusal block gets the policy that refused, so naming the unit at
  # fault reads the same reach.
  def authorize!(predicate, *records)
    return if system?

    checked = policy
    return if checked.public_send(predicate, *records)

    raise Refused, yield(checked)
  end

  # Runs the block's checks against the actor as the database holds it now:
  # a check under a lock must see a grant, role or status changed while the
  # command waited for it. Taking the lock through `execute` happens to clear
  # Rails' query cache too; `uncached` keeps the check sound however it's taken.
  def authorize_structures!(structure_unit_ids, refusal)
    raise Refused, "The system cannot change a structure" if system?

    structure_unit_ids.uniq.each do |structure_unit_id|
      next authorize!(:edit_taxonomy?) { refusal } unless structure_unit_id

      authorize!(:edit_structure_of?, unit_for(structure_unit_id)) { refusal }
    end
  end

  def with_actor_reread
    return yield if system? || @checking_once

    actor = @actor
    ActiveRecord::Base.uncached do
      @actor = actor.reread
      yield
    end
  ensure
    @actor = actor if actor
  end

  # Names the actor in the event, unless the caller already named someone.
  def attributed(options, key)
    actor_id = @actor.person&.id unless system?
    actor_id ? { key => actor_id }.merge(options) : options
  end

  # Built afresh for each check: a command checks again under the structure's
  # lock, and a split checks successors it has just created. Inside {#reading}
  # or {#checking_once} every check shares one.
  def policy = @reading_policy || OrgGraphPolicy.new(@actor, :org_graph)

  # Answers the block's checks from one policy kept for the handler's life,
  # for a screen that asks about many changes and writes nothing.
  def reading
    return yield if @checking_once

    begin
      outer, @reading_policy = @reading_policy, (@read_policy ||= OrgGraphPolicy.new(@actor, :org_graph))
      yield
    ensure
      @reading_policy = outer
    end
  end

  def unit_for(unit_id)
    OrgUnit.find_by(id: unit_id.to_s.downcase)
  end

  # A structure rebuild replays `org_units` and its owners, so a unit can read
  # missing, unowned or not yet retired meanwhile. Taken before any read, the
  # guard only tries the lock, so it can't wait on a rebuild while holding the person.
  # Uncached, and clearing what the request cached, so no read cached before the guard, or during a rebuild, answers here.
  def structure_read(&)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Structure::PROJECTION_NAME) do
      ActiveRecord::Base.connection.clear_query_cache
      ActiveRecord::Base.uncached(&)
    end
  end

  def cannot_place_beneath(parent_id, parent)
    return "Only a tenant admin or an Org Graph editor can place a unit at the root" unless parent_id

    "#{only_owners_of(parent)} can place a unit beneath #{unit_name(parent)}"
  end

  def only_owners_of(unit)
    "Only a tenant admin, an Org Graph editor or #{owners_of(unit)}"
  end

  def owners_of(unit)
    "an owner of #{unit_name(unit)} or a unit above it, or anyone above them in the reporting line"
  end

  # Names the member only to a caller who sees them listed in the Units view,
  # which lists every active person to whoever may open it. Anyone else, and
  # an id that matches no one, reads "that person". A forgotten member gets
  # "their", since the name they now carry would say they were forgotten.
  def only_managers_of(member, checked)
    whose = if !member || member.status != "active" || !checked.show_units? then "that person's"
    elsif member.forgotten? then "their"
    else "#{member.name}'s"
    end
    "Only a tenant admin, an Org Graph editor, #{whose} manager chain while they're active"
  end

  def unit_name(unit)
    unit&.name || "this unit"
  end
end
