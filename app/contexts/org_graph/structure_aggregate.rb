# frozen_string_literal: true

# Event-sourced aggregate for a tenant's organisational structure.
#
# One RES stream per tenant: tenant-{tenant_id}/OrgStructure. It holds the
# taxonomy (the tenant's names for its levels) and every unit's life. A unit
# keeps its id through renames and moves; its name and parent each carry the
# date they took effect.
#
# Every unit names its provider. A unit only accepts a change from the
# provider that supplies it, so a unit mirrored from an HRIS rejects edits
# made in Espalia and changes when the sync says so.
#
# The stream also holds the tenant's provider settings: one provider per
# taxonomy level and one per kind of person fact, Espalia until another is
# set. A level's units come from its provider.
#
class OrgGraph::StructureAggregate
  include Shreddable::AggregateRoot
  prepend OrgGraph::PlanReference::Stamping

  # A unit the command names that the structure doesn't hold, or holds
  # retired. It says which, so a caller can name its own parameter without
  # reading the read model again.
  class UnitUnavailable < RuntimeError
    # @return [Symbol] :unit, or :parent for the unit it would sit beneath
    attr_reader :role
    # @return [String, nil] the unit's name when it is retired
    attr_reader :retired_name

    # @param message [String] the refusal, as other callers of the command read it
    # @param role [Symbol] :unit, or :parent for the unit it would sit beneath
    # @param retired_name [String, nil] the unit's name when it is retired; nil when it is missing
    def initialize(message, role: :unit, retired_name: nil)
      super(message)
      @role = role
      @retired_name = retired_name
    end
  end

  # A dated read that can't say which rules stood on a day: the structure
  # stood withdrawn then, or one side of a held move had more than one set of
  # rules. A command refuses with its message; a page reading the history
  # leaves that choice out.
  class UnreadableHistory < RuntimeError; end

  # The errors a command raises to refuse; any other is a bug. Matched by
  # class, not ancestry, since FrozenError and Date::Error descend from these.
  REFUSALS = [ RuntimeError, ArgumentError, UnitUnavailable, UnreadableHistory ].freeze

  ESPALIA = "espalia"
  # A retirement written before UnitRetired named its withdrawal.
  UNLINKED = :unlinked
  PROVIDERS = OrgGraph::PersonAggregate::PROVIDERS
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  # The kinds of person fact a provider supplies, one per family of person event.
  FACTS = %w[employment_status title level manager cost_centre site employment].freeze
  # The facts an HRIS supplies unless someone chose otherwise. The sync writes
  # these, and connecting an HRIS claims them for it.
  HRIS_FACTS = %w[employment_status title level manager site employment].freeze
  # The parts of a fact an HRIS can be told to read from a field of the tenant's
  # choosing. The rest come from the fields each adapter reads by default.
  MAPPABLE_FIELDS = { "cost_centre" => %w[cost_centre], "site" => %w[country] }.freeze

  Unit = Struct.new(:unit_id, :name, :parent_id, :level_id, :provider, :external_ref, :retired, :owner_ids,
                    :created_on, :changed_on, :retired_on, :creation_id, :never_live, :created_kinds, keyword_init: true)
  Placement = Struct.new(:unit, :parent_id, :until_on, :level_id, :parent_level_id, keyword_init: true)
  # What {#withdrawn_rules_held_across} and {#declared_rules_held_across} read
  # for one side of a move held across a withdrawal: that side's rules, the
  # types among them a unit may change to (no HRIS mirrors them), and those
  # that fit beneath the parent on every day of that side.
  HeldRules = Data.define(:rules, :changeable_kind_ids, :fitting_kind_ids)

  HeldAcross = Data.define(:structure_unit_id, :above, :above_changed_on, :runs, :ending)
  private_constant :HeldAcross

  WITHDRAWABLE = [
    OrgGraph::Events::UnitMoved, OrgGraph::Events::UnitKindChanged, OrgGraph::Events::UnitRenamed,
    OrgGraph::Events::UnitOwnerAdded, OrgGraph::Events::UnitOwnerRemoved
  ].freeze
  private_constant :WITHDRAWABLE

  # A move or type change dated on the day of the change it changes back withdraws that change, so its checks read
  # the structure without it.
  module Withdrawing
    def move_unit(*, effective_on:, changed_back_id: nil, **) = as_withdrawn([ changed_back_id ], effective_on) { super }

    def change_unit_kind(*, effective_on:, changed_back_id: nil, **) = as_withdrawn([ changed_back_id ], effective_on) { super }

    # Each type change a move into another structure wrote has its own change back, on the move's day.
    def change_move_back(*, kinds:, changed_back_id:, effective_on:, **)
      kind_backs = kinds.to_h.values.map { it.to_h.symbolize_keys[:changed_back_id] }
      as_withdrawn([ changed_back_id, *kind_backs ], effective_on) { super }
    end
  end
  prepend Withdrawing

  def initialize
    @levels = []
    @level_rules = {}
    @units = {}
    @parents = {}
    @unit_kinds = {}
    @level_providers = {}
    @level_fields = {}
    @fact_providers = {}
    @fact_fields = {}
    @successions = {}
    @retirements = {}
    @kinds_change_dates = []
    @kind_timelines = {}
    @structures = {}
    @structure_timelines = {}
    @structure_levels = {}
    @structure_changed_on = {}
    @withdrawals = {}
    @renamed_level_ids = {}
    @renamed_on = {}
    @kind_events = []
    @changes = {}
    @changed_back = {}
    @written = {}
    @parent_writes = {}
    @kind_writes = {}
    @touches = {}
    @reinstated = Set.new
    @unmade = {}
    @structure_changes = {}
  end

  # Defines or redefines the tenant's taxonomy, top level first.
  #
  # A level keeps its id through a rename. A level can be dropped only once no
  # unit, retired ones included, holds it on the date or after; a reading of an
  # earlier date still finds it in the dated taxonomy. The levels live units hold must keep their order, or a unit would sit above
  # its own parent.
  #
  # A new level can name its provider, so a level can be added above one an
  # HRIS provides. An existing level changes provider through
  # {#set_level_provider}. Each kind keeps the rules it stated, and a kind
  # that goes leaves every list that named it.
  #
  # @param levels [Array<Hash>] each `{ level_id:, name: }`, top first, with an
  #   optional `provider:` for a new level
  # @param effective_on [Date, String] when the taxonomy took effect, no
  #   earlier than the kinds' last change
  # @param defined_by_id [String, nil] person_id of the actor
  # @raise [ArgumentError] if the levels are empty, blank or duplicated
  # @raise [RuntimeError] if a dropped level is held on or after the date,
  #   naming the units or the last day one held it, a level in use is reordered, or a live unit would be left where
  #   its kind may not sit
  def define_taxonomy(levels, effective_on:, defined_by_id: nil)
    write_taxonomy(levels, effective_on:, defined_by_id:)
  end

  # Whether {#define_taxonomy} would set a provider: a new level that names an HRIS.
  #
  # @param levels [Array<Hash>] as for {#define_taxonomy}
  # @return [Boolean]
  # @raise [ArgumentError, RuntimeError] as {#define_taxonomy} would for a provider it refuses
  def sets_a_level_source?(levels) = new_level_providers(levels).any?

  # Says which kinds a kind's units may sit under, and whether they may sit at
  # the top. A kind may list itself, so its units can nest. Refused while a
  # live unit would be left where the new rule doesn't let it sit.
  #
  # A kind an HRIS provides may sit only at the top, or under one kind above
  # it that an HRIS provides, as the mirror reads one field per kind, top first.
  #
  # @param level_id [String]
  # @param parent_ids [Array<String>] kinds in the taxonomy
  # @param top [Boolean]
  # @param effective_on [Date, String] no earlier than the kinds' last change
  # @param defined_by_id [String, nil] person_id of the actor
  # @param structure_unit_id [String, nil] the unit whose own structure holds
  #   the kind; nil for the top structure
  # @raise [ArgumentError] if a kind is unknown, or the kind could sit nowhere
  # @raise [RuntimeError] if the date is too early, a live unit would no longer
  #   fit, or an HRIS provides the kind and the rules break the HRIS rule
  def set_kind_parents(level_id, parent_ids:, top:, effective_on:, defined_by_id: nil, structure_unit_id: nil)
    level_id = require_id(level_id, "Level id")
    if structure_unit_id
      return redefine_structure(structure_unit_id, effective_on:, defined_by_id:) do |levels|
        raise ArgumentError, "That unit type doesn't exist" unless levels.any? { it[:level_id] == level_id }

        levels.map { it[:level_id] == level_id ? it.merge(parent_level_ids: Array(parent_ids), top:) : it }
      end
    end
    raise ArgumentError, "That unit type doesn't exist" unless level_index(level_id)

    write_taxonomy(@levels, rules: { level_id => kind_rules(level_id, parent_ids, top) }, effective_on:, defined_by_id:)
  end

  # Adds a level Espalia holds below every other level. Works from the levels
  # this stream holds, so a level added meanwhile is kept.
  #
  # Without `parent_ids:` or `top:` the new kind keeps the rule every level was
  # first written under: it may sit under any kind above it, or at the top.
  # With only `top:`, it may sit under any kind above it.
  #
  # @param level_id [String] a new level's id
  # @param name [String]
  # @param parent_ids [Array<String>, nil] the kinds it may sit under; its
  #   own id lets its units nest
  # @param top [Boolean, nil] whether it may sit at the top, with
  #   `parent_ids:`; by default only when it lists no parents
  # @param effective_on [Date, String]
  # @param defined_by_id [String, nil] person_id of the actor
  # @param structure_unit_id [String, nil] the unit whose own structure gains
  #   the kind; nil for the top structure
  # @raise [ArgumentError] if the id is taken, the name blank or taken, or a
  #   parent kind unknown
  def add_level(level_id, name, effective_on:, parent_ids: nil, top: nil, defined_by_id: nil, structure_unit_id: nil)
    level_id = require_id(level_id, "Level id")
    raise ArgumentError, "Level id is taken" if kind_home(level_id)
    if structure_unit_id
      return redefine_structure(structure_unit_id, effective_on:, defined_by_id:) do |levels|
        parents = parent_ids.nil? ? level_ids(levels) : Array(parent_ids)
        [ *levels, { level_id:, name:, parent_level_ids: parents, top: top.nil? ? parent_ids.nil? || parents.empty? : top } ]
      end
    end

    rules = {}
    unless parent_ids.nil? && top.nil?
      parent_ids = level_ids(@levels) if parent_ids.nil?
      rules = { level_id => kind_rules(level_id, parent_ids, top.nil? ? Array(parent_ids).empty? : top) }
    end
    levels = [ *@levels, { level_id:, name: } ]
    write_taxonomy(levels, rules:, effective_on:, defined_by_id:)
  end

  # Removes a level Espalia holds, dated on or after the day after the last
  # day any unit held it, retired units included.
  #
  # @param level_id [String] a level in the current taxonomy
  # @param effective_on [Date, String]
  # @param defined_by_id [String, nil] person_id of the actor
  # @param structure_unit_id [String, nil] the unit whose own structure holds
  #   the level; nil for the top structure
  # @raise [ArgumentError] if the level isn't in the taxonomy or is the last one
  # @raise [RuntimeError] if an HRIS provides the level or a unit holds it on
  #   or after the date
  def remove_level(level_id, effective_on:, defined_by_id: nil, structure_unit_id: nil)
    level_id = require_id(level_id, "Level id")
    if structure_unit_id
      return redefine_structure(structure_unit_id, effective_on:, defined_by_id:) do |levels|
        raise ArgumentError, "That unit type doesn't exist" unless levels.any? { it[:level_id] == level_id }
        raise ArgumentError, "A structure needs at least one unit type; withdraw it instead" if levels.one?

        levels.reject { it[:level_id] == level_id }.map { it.merge(parent_level_ids: it[:parent_level_ids] - [ level_id ]) }
      end
    end
    level = @levels.find { |candidate| candidate[:level_id] == level_id }
    raise ArgumentError, "That unit type doesn't exist" unless level
    unless level_provider(level_id) == ESPALIA
      raise "#{level[:name]} comes from #{HrisConfig.provider_label(level_provider(level_id))}; hand it back to Espalia before removing it"
    end

    define_taxonomy(@levels - [ level ], effective_on:, defined_by_id:)
  end

  # Sets who supplies a taxonomy level's units and, for an HRIS, the field
  # each person's unit at that level is read from. Moving the level to another
  # provider clears its field; restating the same provider with a new field
  # changes only the field. An unchanged setting writes nothing.
  #
  # A level that still holds live units keeps its provider: switching it is a
  # handover, which compares the two first. Levels an HRIS provides sit above
  # every level Espalia holds.
  #
  # @param level_id [String] a level in the current taxonomy
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] today or earlier, no earlier than the kinds' last change
  # @param field [String, nil] the HRIS field id, such as
  #   "work.custom.department_x"; nil keeps the current one for the same provider
  # @param set_by_id [String, nil] person_id of the actor
  # @raise [ArgumentError] if the provider is unknown, or a field is named for Espalia
  # @raise [RuntimeError] if the level is unknown, holds live units while its
  #   provider or field changes, would break the order of providers, would
  #   forbid a placement held since the date, or the date is out of range
  def set_level_provider(level_id, provider, effective_on:, field: nil, set_by_id: nil)
    level_id = require_id(level_id, "Level id")
    provider = require_provider(provider)
    field = require_level_field(provider, field)
    raise "Level is not in the taxonomy" unless level_index(level_id)

    previous = level_provider(level_id)
    if provider == previous
      return if field.nil? || field == @level_fields[level_id]

      raise "Level still holds units read from another field; hand it over instead" if live_units.any? { |unit| unit.level_id == level_id }
    else
      raise "Level still holds units from #{previous}; hand it over instead" if live_units.any? { |unit| unit.level_id == level_id }

      ensure_no_hris_kind_lists!(level_id) if provider == ESPALIA
      ensure_hris_levels_on_top!(level_ids(@levels), level_id => provider)
      ensure_hris_kinds_fit!(with_stated_rules(@levels), level_id => provider)
    end
    ensure_not_before_last_change!(effective_on)
    ensure_units_still_fit!({ level_id => provider }, from: iso_date(effective_on)) unless provider == previous

    apply(OrgGraph::Events::LevelProviderSet.new(data: {
      level_id: level_id,
      provider: provider,
      previous_provider: previous,
      field: field,
      effective_on: iso_date(effective_on),
      set_by_id: set_by_id
    }))
  end

  # Hands a level Espalia holds to an HRIS field. Each of the level's live
  # units must be matched to the field's value it becomes; resolve the rest
  # first, with {#record_succession} or {#retire_unit}. Writes the level's new
  # provider and field, then hands over each matched unit.
  #
  # @param level_id [String] a level Espalia supplies
  # @param provider [String] the HRIS
  # @param field [String] the HRIS field id
  # @param matches [Hash{String => String}] unit_id => the external reference
  #   of the value it becomes, as the mirror would key it
  # @param effective_on [Date, String]
  # @param set_by_id [String, nil] person_id of the actor
  # @raise [ArgumentError, RuntimeError] if the level is not Espalia's, a live
  #   unit is unmatched, a match names another unit, two units share a value,
  #   or the date is out of range
  def hand_over_level(level_id, provider, field:, matches:, effective_on:, set_by_id: nil)
    level_id = require_id(level_id, "Level id")
    provider = require_provider(provider)
    raise ArgumentError, "Hand a level to an HRIS, or hand it back" if provider == ESPALIA
    raise "Level is not in the taxonomy" unless level_index(level_id)
    raise "#{HrisConfig.provider_label(level_provider(level_id))} supplies this level, not Espalia" unless level_provider(level_id) == ESPALIA

    field = require_level_field(provider, field)
    raise ArgumentError, "A handover names the field" unless field

    matches = matches.to_h { |unit_id, ref| [ require_id(unit_id, "Unit id"), ref.to_s.strip ] }
    units = live_units.select { |unit| unit.level_id == level_id }
    unmatched = units.map(&:unit_id) - matches.keys
    raise "Match or resolve every unit first: #{unmatched.map { @units[it].name }.sort.join(', ')}" if unmatched.any?
    raise "Only the level's live units can be matched" unless (matches.keys - units.map(&:unit_id)).empty?
    raise ArgumentError, "Each match needs a reference" if matches.values.any?(&:empty?)
    raise "Two units can't become the same value" unless matches.values.uniq.size == matches.size

    effective_on = iso_date(effective_on)
    ensure_not_before_last_change!(effective_on)
    ensure_hris_levels_on_top!(level_ids(@levels), level_id => provider)
    ensure_hris_kinds_fit!(with_stated_rules(@levels), level_id => provider)
    ensure_units_still_fit!({ level_id => provider }, from: effective_on)
    apply(OrgGraph::Events::LevelProviderSet.new(data: {
      level_id:, provider:, previous_provider: ESPALIA, field:, effective_on:, set_by_id:
    }))
    units.sort_by(&:name).each do |unit|
      apply(handed_over(unit, provider, matches.fetch(unit.unit_id), effective_on, set_by_id, field:, previous_field: nil))
    end
  end

  # Hands a level an HRIS provides back to Espalia. Units and memberships stay
  # as they are; successions and retirements made by the handover stand.
  # The level's field and its units' references are cleared.
  #
  # @param level_id [String] a level an HRIS supplies
  # @param effective_on [Date, String]
  # @param set_by_id [String, nil] person_id of the actor
  # @raise [RuntimeError] if Espalia already holds the level, a level below
  #   it is still the HRIS's, or the date is out of range
  def hand_back_level(level_id, effective_on:, set_by_id: nil)
    level_id = require_id(level_id, "Level id")
    raise "Level is not in the taxonomy" unless level_index(level_id)

    previous = level_provider(level_id)
    raise "Espalia already holds this level" if previous == ESPALIA

    previous_field = @level_fields[level_id]

    effective_on = iso_date(effective_on)
    ensure_not_before_last_change!(effective_on)
    ensure_no_hris_kind_lists!(level_id)
    ensure_hris_levels_on_top!(level_ids(@levels), level_id => ESPALIA)
    apply(OrgGraph::Events::LevelProviderSet.new(data: {
      level_id:, provider: ESPALIA, previous_provider: previous, field: nil, effective_on:, set_by_id:
    }))
    live_units.select { |unit| unit.level_id == level_id }.sort_by(&:name).each do |unit|
      apply(handed_over(unit, ESPALIA, nil, effective_on, set_by_id, field: nil, previous_field:))
    end
  end

  # Sets who supplies a kind of person fact and, for an HRIS, the fields it
  # reads the fact from. A field names its provider in the same event, so no
  # fact Espalia holds has one. Moving a fact to another provider clears its
  # fields; restating the same provider without `fields:` keeps them. An
  # unchanged setting writes nothing, but the first choice is always written,
  # Espalia included, so a later {#claim_facts} knows someone chose.
  #
  # @param fact [String, Symbol] one of {FACTS}
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String]
  # @param fields [Hash{String => String}, nil] the HRIS field path for each
  #   part of the fact named in {MAPPABLE_FIELDS}; nil keeps the current ones
  # @param set_by_id [String, nil] person_id of the actor
  # @raise [ArgumentError] if the fact, the provider or a field is unknown, or
  #   a field is named for Espalia
  def set_fact_provider(fact, provider, effective_on:, fields: nil, set_by_id: nil)
    fact = fact.to_s
    raise ArgumentError, "Unknown fact: #{fact}" unless FACTS.include?(fact)

    provider = require_provider(provider)
    unchanged = @fact_providers[fact] == provider
    current_fields = @fact_fields.fetch(fact, {})
    fields = fields.nil? && unchanged ? current_fields : require_fields(fact, provider, fields)
    return if unchanged && fields == current_fields

    previous = @fact_providers.fetch(fact, ESPALIA)

    apply(OrgGraph::Events::FactProviderSet.new(data: {
      fact: fact,
      provider: provider,
      previous_provider: previous,
      fields: fields,
      effective_on: iso_date(effective_on),
      set_by_id: set_by_id
    }))
  end

  # Hands each fact nobody has chosen a provider for to this one. A fact whose
  # provider was ever set, to anyone, keeps it, so running this again only
  # reaches facts added to the list since.
  #
  # @param facts [Array<String, Symbol>] each one of {FACTS}
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String]
  # @param set_by_id [String, nil] person_id of the actor
  # @return [Array<String>] the facts it claimed
  def claim_facts(facts, provider, effective_on:, set_by_id: nil)
    unclaimed = facts.map(&:to_s).uniq.reject { |fact| @fact_providers.key?(fact) }
    unclaimed.each { |fact| set_fact_provider(fact, provider, effective_on:, set_by_id:) }
    unclaimed.select { |fact| @fact_providers[fact] == provider }
  end

  # Creates a unit.
  #
  # @param unit_id [String] UUID for the unit
  # @param name [String]
  # @param level_id [String] a level in the current taxonomy
  # @param parent_id [String, nil] a live unit of a kind the unit's kind may sit
  #   beneath; nil at the top, where its kind must be allowed to sit
  # @param provider [String] the level's provider: "espalia", or the HRIS that supplies the unit
  # @param external_ref [String, nil] the provider's own reference; required for
  #   a mirrored unit, absent for one Espalia holds
  # @param effective_on [Date, String]
  # @param created_by_id [String, nil] person_id of the actor
  # @param withdrawn_level_id [String, nil] for a unit created beneath a
  #   structure and dated before a day it was withdrawn, or declared again,
  #   which is refused without one: the type the unit takes while the
  #   structure stood withdrawn. level_id is then its type while the structure
  #   stood declared. See {#create_held_across}
  # @raise [ArgumentError, RuntimeError] if any invariant above fails
  def create_unit(unit_id, name, level_id:, effective_on:, parent_id: nil, provider: ESPALIA,
                  external_ref: nil, created_by_id: nil, withdrawn_level_id: nil)
    unit_id = require_id(unit_id, "Unit id")
    level_id = require_id(level_id, "Level id")
    parent_id = require_id(parent_id, "Parent id") if parent_id
    raise "Unit already exists" if @units.key?(unit_id)

    name = require_name(name)
    provider = require_provider(provider)
    external_ref = external_ref.presence
    raise ArgumentError, "A mirrored unit needs the provider's reference" if provider != ESPALIA && external_ref.nil?
    raise ArgumentError, "A unit Espalia holds has no external reference" if provider == ESPALIA && external_ref
    if withdrawn_level_id
      raise ArgumentError, "A mirrored unit takes no withdrawn type" unless provider == ESPALIA

      withdrawn_level_id = require_id(withdrawn_level_id, "Withdrawn level id")
      created = create_held_across(unit_id, name, level_id, withdrawn_level_id, parent_id:, on: iso_date(effective_on), created_by_id:)
      return created if created
    end
    raise "Level is not in the taxonomy" unless kind_home(level_id)
    if external_ref && live_units.any? { |unit| unit.provider == provider && unit.external_ref == external_ref }
      raise "A live unit already mirrors #{provider} #{external_ref}"
    end

    raise "#{HrisConfig.provider_label(level_provider(level_id))} supplies this level's units" unless provider == level_provider(level_id)

    effective_on = iso_date(effective_on)
    if provider == ESPALIA && (supplier, day = supplied_otherwise(level_id, ESPALIA, from: effective_on))
      raise "#{HrisConfig.provider_label(supplier)} supplied this level's units on #{day}"
    end
    ensure_placeable!(provider, level_id, parent_id, on: effective_on)

    apply(OrgGraph::Events::UnitCreated.new(data: {
      unit_id: unit_id,
      name: name,
      parent_id: parent_id,
      level_id: level_id,
      provider: provider,
      external_ref: external_ref,
      effective_on: effective_on,
      created_by_id: created_by_id
    }))
  end

  # Renames a unit. An unchanged name writes nothing.
  #
  # @param unit_id [String]
  # @param name [String]
  # @param effective_on [Date, String]
  # @param provider [String] who supplies the change; must be the unit's own
  # @param renamed_by_id [String, nil]
  # @param changed_back_id [String, nil] the event this changes back
  def rename_unit(unit_id, name, effective_on:, provider: ESPALIA, renamed_by_id: nil, changed_back_id: nil)
    unit = editable_unit!(unit_id, provider)
    unit_id = unit.unit_id
    name = require_name(name)
    return if name == unit.name

    effective_on = dated_after_creation(unit, effective_on)
    apply(OrgGraph::Events::UnitRenamed.new(data: {
      unit_id: unit_id,
      name: name,
      previous_name: unit.name,
      provider: unit.provider,
      effective_on: effective_on,
      renamed_by_id: renamed_by_id,
      changed_back_id: changed_back_id
    }))
  end

  # Moves a unit beneath another parent. An unchanged parent writes nothing.
  #
  # @param unit_id [String]
  # @param parent_id [String, nil] a live unit of a kind the unit's kind may sit
  #   beneath, and not the unit or one below it; nil to move it to the top
  # @param effective_on [Date, String]
  # @param provider [String] who supplies the change; must be the unit's own
  # @param conversion [Hash{String => String}, nil] for a move into another
  #   structure: each type held in the moved subtree, to the type of that
  #   structure it takes. See {#move_across_structures}
  # @param withdrawn_conversion [Hash{String => String}, nil] for a move held
  #   across a withdrawal, which is refused without one: each type held in the
  #   moved subtree, to the type it takes while the structure stood withdrawn.
  #   See {#move_held_across}
  # @param moved_by_id [String, nil]
  # @param changed_back_id [String, nil] the event this changes back
  def move_unit(unit_id, parent_id, effective_on:, conversion: nil, withdrawn_conversion: nil, provider: ESPALIA, moved_by_id: nil,
                changed_back_id: nil)
    unit = editable_unit!(unit_id, provider)
    unit_id = unit.unit_id
    parent_id = require_id(parent_id, "Parent id") if parent_id
    effective_on = dated_after_creation(unit, effective_on)
    until_on = @parents[unit_id].keys.select { it > effective_on }.min
    if withdrawn_conversion
      live_unit!(parent_id, role: :parent) if parent_id
      if changed_back_id.nil? && (held = held_across(unit, parent_id, effective_on, until_on))
        return move_held_across(unit, parent_id, held, conversion, withdrawn_conversion, on: effective_on, moved_by_id:)
      end
      unless changed_back_id.nil? && structure_withdrawn_within?(parent_id, effective_on, until_on)
        raise ArgumentError, "A withdrawn conversion is only for a move held across a withdrawal"
      end
    end
    return move_across_structures(unit, parent_id, conversion, effective_on:, until_on:, moved_by_id:) unless conversion.nil?
    return if parent_id == parent_on(unit_id, effective_on)

    raise "A unit can't move beneath itself or a unit below it" if parent_id && loops?(unit_id, parent_id, from: effective_on)
    ensure_same_structure!(unit, parent_id, on: effective_on, until_on:)
    ensure_placeable!(unit.provider, unit.level_id, parent_id, on: effective_on, unit_id:, until_on:)

    apply(OrgGraph::Events::UnitMoved.new(data: {
      unit_id: unit_id,
      parent_id: parent_id,
      previous_parent_id: parent_on(unit_id, effective_on),
      provider: unit.provider,
      effective_on: effective_on,
      moved_by_id: moved_by_id,
      changed_back_id: changed_back_id
    }))
  end

  # Changes a unit's kind in place, keeping its id, name, place, owners and
  # members. An unchanged kind writes nothing.
  #
  # The new kind must sit where the unit sits, and each sub-unit must sit
  # beneath it, on every day from the change's date, by the rules each day had.
  #
  # @param unit_id [String] a live unit Espalia holds
  # @param level_id [String] a kind Espalia supplies
  # @param effective_on [Date, String] no earlier than the unit's last change of kind, and no later than today
  # @param provider [String] who supplies the change; must be the unit's own
  # @param kind_changed_by_id [String, nil]
  # @param changed_back_id [String, nil] the event this changes back
  # @raise [RuntimeError] naming every unit that wouldn't fit
  def change_unit_kind(unit_id, level_id, effective_on:, provider: ESPALIA, kind_changed_by_id: nil, changed_back_id: nil)
    unit = editable_unit!(unit_id, provider)
    unit_id = unit.unit_id
    level_id = require_id(level_id, "Level id")
    raise "That unit type doesn't exist" unless kind_home(level_id)
    raise "#{HrisConfig.provider_label(level_provider(level_id))} supplies #{level_name(level_id)} units" unless level_provider(level_id) == unit.provider
    return if level_id == unit.level_id

    effective_on = dated_after_creation(unit, effective_on)
    last_change = @unit_kinds[unit_id].keys.max
    raise "The unit's type last changed on #{last_change}, so date this then or later" if effective_on < last_change
    raise "A unit's type can't change after today" if effective_on > today
    if unit.provider == ESPALIA && (supplier, day = supplied_otherwise(level_id, ESPALIA, from: effective_on))
      raise "#{HrisConfig.provider_label(supplier)} supplied #{level_name(level_id)} units on #{day}"
    end

    ensure_kind_fits!(unit, level_id)
    ensure_kind_fitted_since!(unit, level_id, from: effective_on)

    apply(OrgGraph::Events::UnitKindChanged.new(data: {
      unit_id: unit_id,
      level_id: level_id,
      previous_level_id: unit.level_id,
      provider: unit.provider,
      effective_on: effective_on,
      kind_changed_by_id: kind_changed_by_id,
      changed_back_id: changed_back_id
    }))
  end

  # Gives a unit a structure of its own: unit types that govern the units
  # beneath it, down to any unit that declares one in turn. Each unit it
  # governs changes to the type the conversion names, in the same change,
  # keeping its id, owners, members and history.
  #
  # @param unit_id [String] a live unit with no structure of its own; an HRIS
  #   may provide it, though none of the units beneath it
  # @param levels [Array<Hash>] top first, each `{ level_id:, name:, parent_level_ids:, top: }`,
  #   with `copied_from_level_id:` naming the type of `copied_from` it copies
  # @param conversion [Hash{String => String}] the type each unit beneath
  #   holds now, to the new type it takes; every type held beneath needs one
  # @param copied_from [String, nil] "top", or the unit whose structure it
  #   copies; nil for a fresh one
  # @param effective_on [Date, String] no later than today, and no earlier than
  #   the structure's last change or any change beneath it
  # @param defined_by_id [String, nil]
  # @raise [ArgumentError, RuntimeError] naming what doesn't fit
  def declare_structure(unit_id, levels:, conversion:, effective_on:, copied_from: nil, defined_by_id: nil)
    unit = live_unit!(unit_id)
    raise "#{unit.name} already has its own structure" if @structures.key?(unit.unit_id)

    copied_from = copy_source(copied_from)
    levels = declared_levels(levels, copied_from)
    governed = governed_by(unit.unit_id)
    ensure_all_espalia!(governed, unit)

    effective_on = structure_dated!(unit, governed, effective_on)
    conversion = converted!(governed, conversion, into: OrgGraph::Taxonomy.new(levels), label: "#{unit.name}'s structure", on: effective_on) do |parent_id|
      parent_id == unit.unit_id ? nil : parent_id
    end
    apply(OrgGraph::Events::TaxonomyDefined.new(data: {
      levels:, previous_levels: [], structure_unit_id: unit.unit_id, copied_from:, conversion:,
      effective_on:, defined_by_id:
    }))
    apply_conversion(governed, conversion, effective_on, defined_by_id)
  end

  # Withdraws a unit's own structure, so the structure above governs the units
  # beneath it again. Each changes to the type the conversion names, in the
  # same change.
  #
  # @param unit_id [String] a live unit with a structure of its own
  # @param conversion [Hash{String => String}] each type held beneath, to a type
  #   of the structure above that Espalia manages
  # @param effective_on [Date, String] as for {#declare_structure}
  # @param withdrawn_by_id [String, nil]
  # @raise [ArgumentError, RuntimeError] naming what doesn't fit
  def withdraw_structure(unit_id, conversion:, effective_on:, withdrawn_by_id: nil)
    unit = live_unit!(unit_id)
    raise "#{unit.name} has no structure of its own" unless @structures.key?(unit.unit_id)

    governed = governed_by(unit.unit_id)
    effective_on = structure_dated!(unit, governed, effective_on)
    above = structure_in_force(unit.unit_id)
    conversion = converted!(governed, conversion, into: kinds_at(above), label: structure_label(above), on: effective_on, &:itself)
    ensure_joined!(unit.unit_id, above, effective_on)
    ensure_converted_since!(governed, conversion, effective_on, structure_unit_id: above)
    apply(withdrawal(unit, conversion:, effective_on:, withdrawn_by_id:))
    apply_conversion(governed, conversion, effective_on, withdrawn_by_id)
  end

  # Changes a declaration back: withdraws the unit's own structure, and each
  # unit it governs goes back to the type it held before. A per-type
  # conversion can't say that once the declaration made two types one.
  #
  # @param unit_id [String] a live unit with a structure of its own
  # @param kinds [Hash{String => Hash}] per unit it governs, `{ level_id:, changed_back_id: }`:
  #   the type it goes back to, and the event that changed it
  # @param changed_back_id [String] the declaration
  # @param effective_on [Date, String] as for {#declare_structure}
  # @param withdrawn_by_id [String, nil]
  # @raise [RuntimeError] naming what doesn't fit
  def change_declaration_back(unit_id, kinds:, changed_back_id:, effective_on:, withdrawn_by_id: nil)
    unit = live_unit!(unit_id)
    raise "#{unit.name} has no structure of its own" unless @structures.key?(unit.unit_id)

    governed = governed_by(unit.unit_id)
    ensure_all_espalia!(governed, unit)
    kind_of = restored_kinds!(governed, kinds, unit)
    effective_on = structure_dated!(unit, governed, effective_on)
    above = structure_in_force(unit.unit_id)
    ensure_restorable!(governed, kind_of, into: kinds_at(above), label: structure_label(above), on: effective_on, &:itself)
    ensure_joined!(unit.unit_id, above, effective_on)
    ensure_fits_since!(governed.map(&kind_of).uniq, effective_on, structure_unit_id: above) do |rules, label|
      ensure_fits!(governed, into: rules, label:, kind_of:, &:itself)
    end
    apply(withdrawal(unit, conversion: restored_conversion(governed, kind_of), effective_on:,
                           withdrawn_by_id:, changed_back_id:))
    restore_kinds(governed, kinds, effective_on, withdrawn_by_id)
  end

  # Changes a withdrawal back: declares the structure again with the same
  # unit types, keeping their ids, so each reads as one line in history.
  # Each unit beneath goes back to the type it held in it.
  #
  # @param unit_id [String] a live unit with no structure of its own
  # @param levels [Array<Hash>] the types withdrawn, as the withdrawal recorded them
  # @param kinds [Hash{String => Hash}] as for {#change_declaration_back}
  # @param changed_back_id [String] the withdrawal
  # @param effective_on [Date, String] as for {#declare_structure}
  # @param defined_by_id [String, nil]
  # @raise [ArgumentError, RuntimeError] naming what doesn't fit
  def change_withdrawal_back(unit_id, levels:, kinds:, changed_back_id:, effective_on:, defined_by_id: nil)
    declare_withdrawn_again(unit_id, levels:, kinds:, changed_back_id:, effective_on:, defined_by_id:)
  end

  # Changes back a move between structures: the unit goes back beneath its
  # old parent, and it and each unit that moved with it go back to the type
  # its own entry says it held. A conversion can't say that once the move
  # made two types one.
  #
  # @param unit_id [String] the unit that moved
  # @param parent_id [String, nil] the parent it moved from
  # @param kinds [Hash{String => Hash}] as for {#change_declaration_back}, per unit that moved
  # @param changed_back_id [String] the move
  # @param effective_on [Date, String] as for {#move_unit}
  # @param moved_by_id [String, nil]
  # @raise [RuntimeError] naming what doesn't fit
  def change_move_back(unit_id, parent_id, kinds:, changed_back_id:, effective_on:, moved_by_id: nil)
    unit = editable_unit!(unit_id, ESPALIA)
    parent_id = require_id(parent_id, "Parent id") if parent_id
    live_unit!(parent_id, role: :parent) if parent_id
    into = structure_beneath(parent_id)
    from = structure_in_force(unit.unit_id)
    raise "A unit can't move beneath itself or a unit below it" if parent_id && loops?(unit.unit_id, parent_id, from: iso_date(effective_on))

    moved = @structures.key?(unit.unit_id) ? [ unit ] : [ unit, *governed_by(unit.unit_id) ]
    if (supplied = moved.find { it.provider != ESPALIA })
      raise supplied_elsewhere_refusal(supplied)
    end
    kind_of = restored_kinds!(moved, kinds, unit)
    on = moved_across_dated!(moved, parent_id, from, into, effective_on)
    seated = parent_id == into ? nil : parent_id
    seat = ->(above_id) { above_id == unit.parent_id ? seated : above_id }
    ensure_restorable!(moved, kind_of, into: kinds_at(into), label: structure_label(into), on:, &seat)
    ensure_not_withdrawn_since!(parent_id, on)
    ensure_fits_since!(moved.map(&kind_of).uniq, on, structure_unit_id: into) do |rules, label|
      ensure_fits!(moved, into: rules, label:, kind_of:, &seat)
    end

    apply(OrgGraph::Events::UnitMoved.new(data: {
      unit_id: unit.unit_id, parent_id:, previous_parent_id: unit.parent_id, provider: unit.provider,
      effective_on: on, moved_by_id:, conversion: restored_conversion(moved, kind_of), changed_back_id:,
      structure_left_id: from, structure_joined_id: into
    }))
    restore_kinds(moved, kinds, on, moved_by_id)
  end

  # Changes back a move held across a structure's withdrawal, or its
  # declaration again: the unit goes back beneath its old parent from the
  # move's date, and each type change the move wrote is undone on its own
  # day, to the type the unit held before the move. Where that type already
  # stood on a later day, the undo writes it again, so each type change has
  # its own inverse.
  #
  # @param unit_id [String] the unit that moved
  # @param parent_id [String, nil] the parent it moved from
  # @param kinds [Hash{String => Array<Hash>}] per unit that moved, each type
  #   change the move wrote, oldest first, as `{ effective_on:, level_id:, changed_back_id: }`:
  #   its date, the type the unit held before the move, and the type change
  # @param changed_back_id [String] the move
  # @param effective_on [Date, String] the move's own date
  # @param moved_by_id [String, nil]
  # @raise [RuntimeError] naming what doesn't fit
  def change_held_move_back(unit_id, parent_id, kinds:, changed_back_id:, effective_on:, moved_by_id: nil)
    unit = editable_unit!(unit_id, ESPALIA)
    parent_id = require_id(parent_id, "Parent id") if parent_id
    live_unit!(parent_id, role: :parent) if parent_id
    on = iso_date(effective_on)
    raise "A unit can't move beneath itself or a unit below it" if parent_id && loops?(unit.unit_id, parent_id, from: on)

    moved = @structures.key?(unit.unit_id) ? [ unit ] : [ unit, *governed_by(unit.unit_id) ]
    if (supplied = moved.find { it.provider != ESPALIA })
      raise supplied_elsewhere_refusal(supplied)
    end
    kinds = held_kinds!(moved, kinds, unit)
    kind_of = ->(child) { kinds.dig(child.unit_id, 0, :level_id) || child.level_id }
    into = structure_beneath(parent_id)
    held_back_dated!(moved, parent_id, into, on, kinds)
    seated = parent_id == into ? nil : parent_id
    seat = ->(above_id) { above_id == unit.parent_id ? seated : above_id }
    ensure_restorable!(moved, kind_of, into: kinds_at(into), label: structure_label(into), on: nil, &seat)
    kinds.each_value do |changes|
      changes.each_with_index do |change, index|
        ensure_espalia_since!([ change[:level_id] ], change[:effective_on], before: changes[index + 1]&.fetch(:effective_on))
      end
    end
    ensure_not_withdrawn_since!(parent_id, on)
    ensure_fits_since!(moved.map(&kind_of).uniq, on, structure_unit_id: into) do |rules, label|
      ensure_fits!(moved, into: rules, label:, kind_of:, &seat)
    end

    apply(OrgGraph::Events::UnitMoved.new(data: {
      unit_id: unit.unit_id, parent_id:, previous_parent_id: unit.parent_id, provider: unit.provider, effective_on: on, moved_by_id:,
      conversion: moved.group_by { kind_on(it.unit_id, on) }.filter_map { |held, units| [ held, kind_of.(units.first) ] if units.map(&kind_of).uniq.one? }.to_h,
      changed_back_id:, structure_left_id: structure_above_on(unit.unit_id, on), structure_joined_id: into
    }))
    moved.flat_map { |child| kinds.fetch(child.unit_id, []).map { [ child, it ] } }.sort_by.with_index { |(_, change), index| [ change[:effective_on], index ] }
         .each do |child, change|
      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: child.unit_id, level_id: change[:level_id], previous_level_id: kind_on(child.unit_id, change[:effective_on]),
        provider: child.provider, effective_on: change[:effective_on], kind_changed_by_id: moved_by_id, changed_back_id: change[:changed_back_id]
      }))
    end
  end

  # Changes back a creation held across a structure's withdrawal, or its
  # declaration again, as one change on the creation's own date: each type
  # change the creation wrote is undone on its own day, newest first, then the
  # unit retires on its first day, so it reads as never made.
  #
  # @param unit_id [String] the unit created
  # @param kinds [Array<String>] the type changes the creation wrote
  # @param changed_back_id [String] the creation
  # @param effective_on [Date, String] the creation's own date
  # @param retired_by_id [String, nil]
  # @raise [RuntimeError] naming what stands in the way
  def change_held_creation_back(unit_id, kinds:, changed_back_id:, effective_on:, retired_by_id: nil)
    unit = editable_unit!(unit_id, ESPALIA)
    held = unit.created_kinds
    raise "#{unit.name} wasn't created across a withdrawal" unless held && unit.creation_id == changed_back_id
    on = iso_date(effective_on)
    raise "A creation held across a withdrawal changes back on its own date, #{unit.created_on}" unless on == unit.created_on
    raise "These aren't the type changes #{unit.name}'s creation wrote" unless kinds.map(&:to_s).sort == held.keys.sort
    last = held.values.map { it[:effective_on] }.max || unit.created_on
    if unit.changed_on > last || live_units.any? { it.parent_id == unit.unit_id }
      raise "#{unit.name} has changed since it was created, so its creation can't be changed back"
    end

    held.sort_by { |_, kind| kind[:effective_on] }.reverse_each do |kind_id, kind|
      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: unit.unit_id, level_id: kind[:previous_level_id], previous_level_id: kind_on(unit.unit_id, kind[:effective_on]),
        provider: ESPALIA, effective_on: kind[:effective_on], kind_changed_by_id: retired_by_id, changed_back_id: kind_id
      }))
    end
    apply(retirement(unit, effective_on: on, retired_by_id:, withdrawal_id: nil, changed_back_id:))
  end

  # Retires a unit. Its live sub-units must be moved or retired first. A unit
  # with a structure of its own gives it up in the same change, whoever
  # supplies the retirement, so changing the retirement back can restore both.
  #
  # @param unit_id [String]
  # @param effective_on [Date, String]
  # @param provider [String] who supplies the change; must be the unit's own
  # @param retired_by_id [String, nil]
  # @param changed_back_id [String, nil] the creation this changes back
  def retire_unit(unit_id, effective_on:, provider: ESPALIA, retired_by_id: nil, changed_back_id: nil)
    effective_on = iso_date(effective_on)
    unit = retirable_unit!(unit_id, provider, on: effective_on)

    retire(unit, effective_on:, retired_by_id:, provider:, changed_back_id:)
  end

  # Changes a retirement back: the unit exists again from its retirement
  # date, beneath the same parent with the same type and owners, so it reads
  # as never retired. A structure the retirement withdrew is declared again
  # with the same type ids. Its members come back through their own changes
  # back, once it is live.
  #
  # @param unit_id [String] a unit Espalia holds, retired other than through a succession
  # @param changed_back_id [String] the retirement
  # @param effective_on [Date, String] the retirement's own date
  # @param levels [Array<Hash>, nil] the types the retirement withdrew, as the
  #   withdrawal recorded them; nil when it withdrew none
  # @param withdrawal_id [String, nil] that withdrawal, which the retirement
  #   must name; one recorded before retirements named their structure takes none
  # @param reinstated_by_id [String, nil]
  # @param returning [Array<String>] units whose retirements come back in the same write,
  #   so their placements don't date the structure
  # @param ends_kept [Integer] how many ends the retirement held back stayed where they were
  # @param kept_cap_ids [Array<String>] the caps in the retirement's own cause whose ends stayed
  # @param superseded_cap_ids [Array<String>] the caps in the retirement's own cause a later cap replaced
  # @param held_kinds [Hash{String => Symbol}] for each withdrawn type another structure held since,
  #   :leave_out to bring the structure back without it, or :new_id to bring it back under a new id;
  #   a unit of a type given a new id, whether it returns now or later, takes the new id
  # @raise [RuntimeError] naming what stands in the way
  def change_retirement_back(unit_id, changed_back_id:, effective_on:, levels: nil, withdrawal_id: nil, reinstated_by_id: nil,
                             returning: [], ends_kept: 0, kept_cap_ids: [], superseded_cap_ids: [], held_kinds: {})
    unit = reinstatable_unit!(unit_id, changed_back_id)
    on = iso_date(effective_on)
    raise "A retirement changes back on its own date, #{unit.retired_on}" unless on == unit.retired_on
    raise ArgumentError, "A withdrawn structure needs both its types and its withdrawal" if levels.nil? != withdrawal_id.nil?
    linked = @retirements.dig(unit.unit_id, :withdrawal)
    if linked == UNLINKED
      if withdrawal_id
        raise "#{unit.name}'s retirement was recorded before retirements named their structure, so it can't be matched to a withdrawal"
      end
    elsif linked != withdrawal_id
      raise "That isn't the structure #{unit.name}'s retirement withdrew"
    end
    withdrawn = withdrawal_id && @withdrawals.fetch(withdrawal_id)
    raise ArgumentError, "Only a withdrawn structure has types to bring back" if held_kinds.present? && !withdrawal_id
    levels, renamed = withdrawn_levels!(unit, levels, withdrawal_id, held_kinds:, returning:) if withdrawal_id

    level_id = returning_kind(unit)
    ensure_placeable!(unit.provider, level_id, unit.parent_id, on:, unit_id: unit.unit_id,
                                     returning_as: (level_id unless level_id == unit.level_id))
    if withdrawal_id
      redeclaration = withdrawn_redeclaration!(unit, levels:, kinds: {}, effective_on: on, withdrawn_on: withdrawn.fetch(:on),
                                                     returning:, renamed:)
    end
    apply(OrgGraph::Events::UnitReinstated.new(data: {
      unit_id: unit.unit_id, provider: unit.provider, effective_on: on, reinstated_by_id:, changed_back_id:
    }.merge(ends_kept.positive? ? { ends_kept: } : {}, kept_cap_ids.any? ? { kept_cap_ids: } : {},
            superseded_cap_ids.any? ? { superseded_cap_ids: } : {})))
    redeclare(redeclaration, changed_back_id: withdrawal_id, defined_by_id: reinstated_by_id) if withdrawal_id
    retypes(unit, level_id, on).reduce(unit.level_id) do |previous_level_id, (retyped_to, retyped_on)|
      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: unit.unit_id, level_id: retyped_to, previous_level_id:, provider: unit.provider, effective_on: retyped_on,
        kind_changed_by_id: reinstated_by_id
      }))
      retyped_to
    end
  end

  # States that the successors carry on from the predecessors: a split, a
  # merge or a replacement. Nothing else ever links two units.
  #
  # Restating a succession exactly writes nothing, apart from retiring any
  # predecessor still live when asked to. A unit can't come to precede
  # itself, so no chain of successions loops back.
  #
  # @param succession_id [String] UUID for the succession
  # @param predecessor_ids [Array<String>] units that came before, live or retired
  # @param successor_ids [Array<String>] live units that carry on from them
  # @param effective_on [Date, String]
  # @param retire_predecessors [Boolean] also retire each live predecessor,
  #   naming the succession, so its members move instead of leaving
  # @param provider [String] who supplies a retirement; must be each
  #   predecessor's own
  # @param stated_by_id [String, nil] person_id of the actor
  # @raise [ArgumentError, RuntimeError] if a unit is missing or the link is impossible
  def record_succession(succession_id, predecessor_ids:, successor_ids:, effective_on:, retire_predecessors: false,
                        provider: ESPALIA, stated_by_id: nil)
    succession_id = require_id(succession_id, "Succession id")
    predecessor_ids = require_ids(predecessor_ids, "predecessor")
    successor_ids = require_ids(successor_ids, "successor")
    effective_on = iso_date(effective_on)
    succession = { predecessor_ids: predecessor_ids.sort, successor_ids: successor_ids.sort, effective_on: effective_on }
    restated = @successions[succession_id] == succession
    raise "Succession already exists" if @successions.key?(succession_id) && !restated

    unless restated
      raise ArgumentError, "A unit can't succeed itself" if predecessor_ids.intersect?(successor_ids)
      raise "Unit not found" unless (predecessor_ids + successor_ids).all? { |id| @units.key?(id) }
      raise "A unit can't come to precede itself" if preceded_by(predecessor_ids).intersect?(successor_ids)

      ensure_one_structure!(predecessor_ids + successor_ids) unless merge?(predecessor_ids, successor_ids, retire_predecessors)
      latest = (predecessor_ids + successor_ids).map { |id| @units[id] }.max_by(&:created_on)
      raise "A succession can't predate #{latest.name}, created on #{latest.created_on}" if effective_on < latest.created_on
    end

    retiring = retire_predecessors ? predecessor_ids.map { |id| @units[id] }.reject(&:retired) : []
    retiring = retiring.sort_by { |unit| [ -ancestor_ids(unit.unit_id).size, -kind_position(unit.level_id) ] }
    if (!restated || retiring.any?) && successor_ids.any? { |id| @units[id].retired }
      raise "A successor must be live"
    end
    retiring.each { |unit| retirable_unit!(unit.unit_id, provider, on: effective_on, retiring: retiring) }

    unless restated
      apply(OrgGraph::Events::UnitSucceeded.new(data: {
        succession_id: succession_id,
        **succession,
        stated_by_id: stated_by_id
      }))
    end
    retiring.each do |unit|
      retire(unit, effective_on:, retired_by_id: stated_by_id, provider:, succession_id:, successor_ids: succession[:successor_ids])
    end
  end

  # Names a person as one of a unit's owners. A unit can have several, none
  # primary. Ownership is Espalia's to state, so a unit an HRIS supplies takes
  # owners too. An existing owner writes nothing.
  #
  # @param unit_id [String] a live unit
  # @param person_id [String] UUID of the owner
  # @param effective_on [Date, String]
  # @param added_by_id [String, nil] person_id of the actor
  # @param changed_back_id [String, nil] the event this changes back
  # @raise [ArgumentError] if an id isn't a UUID or the date is invalid
  # @raise [RuntimeError] if the unit is unknown or retired
  def add_unit_owner(unit_id, person_id, effective_on:, added_by_id: nil, changed_back_id: nil)
    unit = live_unit!(unit_id)
    person_id = require_id(person_id, "Person id")
    return if unit.owner_ids.include?(person_id)

    apply(OrgGraph::Events::UnitOwnerAdded.new(data: {
      unit_id: unit.unit_id, person_id: person_id, effective_on: iso_date(effective_on),
      added_by_id: added_by_id, changed_back_id: changed_back_id
    }))
  end

  # Removes one of a unit's owners. A person who isn't one writes nothing.
  #
  # @param unit_id [String] a live unit
  # @param person_id [String]
  # @param effective_on [Date, String]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param changed_back_id [String, nil] the event this changes back
  # @raise [ArgumentError] if an id isn't a UUID or the date is invalid
  # @raise [RuntimeError] if the unit is unknown or retired
  def remove_unit_owner(unit_id, person_id, effective_on:, removed_by_id: nil, changed_back_id: nil)
    unit = live_unit!(unit_id)
    person_id = require_id(person_id, "Person id")
    return unless unit.owner_ids.include?(person_id)

    apply(OrgGraph::Events::UnitOwnerRemoved.new(data: {
      unit_id: unit.unit_id, person_id: person_id, effective_on: iso_date(effective_on),
      removed_by_id: removed_by_id, changed_back_id: changed_back_id
    }))
  end

  on OrgGraph::Events::TaxonomyDefined do |event|
    levels = event.data[:levels].map { |level| level.to_h.symbolize_keys }
    if (structure_unit_id = event.data[:structure_unit_id])
      define_declared_structure(structure_unit_id, levels, event.data[:effective_on])
      if event.data[:renamed_level_ids]
        (@renamed_level_ids[structure_unit_id] ||= {}).merge!(event.data[:renamed_level_ids].to_h)
        event.data[:renamed_level_ids].to_h.each_value { @renamed_on[it] = iso_date(event.data[:effective_on]) }
      end
      @withdrawals[event.event_id] = { unit_id: structure_unit_id, on: event.data[:effective_on].to_s } if levels.empty?
    else
      define_top_structure(levels, event)
    end
    @kind_events << event
    @withdrawals[event.event_id][:write] = @kind_events.size if structure_unit_id && levels.empty?
  end

  on OrgGraph::Events::LevelProviderSet do |event|
    @taxonomy = nil
    @kinds_change_dates << event.data[:effective_on] if event.data[:effective_on]
    @level_providers[event.data[:level_id]] = event.data[:provider]
    @level_fields[event.data[:level_id]] = event.data[:field]
    revise_kind(event.data[:level_id], event.data[:effective_on]) { |kind| kind&.merge(provider: event.data[:provider]) }
    @kind_events << event
  end

  on OrgGraph::Events::FactProviderSet do |event|
    @fact_providers[event.data[:fact]] = event.data[:provider]
    @fact_fields[event.data[:fact]] = (event.data[:fields] || {}).transform_keys(&:to_s)
  end

  on OrgGraph::Events::UnitCreated do |event|
    data = event.data
    @units[data[:unit_id]] = Unit.new(
      unit_id: data[:unit_id], name: data[:name], parent_id: data[:parent_id], level_id: data[:level_id],
      provider: data[:provider], external_ref: data[:external_ref], retired: false, owner_ids: Set.new,
      created_on: data[:effective_on], changed_on: data[:effective_on], creation_id: event.event_id
    )
    @units[data[:unit_id]].created_kinds = {} if data[:structure_held_across_id]
    write_parent(data[:unit_id], data[:effective_on], data[:parent_id])
    write_kind(data[:unit_id], data[:effective_on], data[:level_id])
    touch(data[:parent_id], data[:effective_on], by: event.event_id)
  end

  on OrgGraph::Events::UnitKindChanged do |event|
    unit = @units.fetch(event.data[:unit_id])
    if event.data[:created_id]
      unit.created_kinds[event.event_id] = event.data.slice(:effective_on, :previous_level_id)
    end
    write_kind(unit.unit_id, event.data[:effective_on], event.data[:level_id])
    touch(unit.unit_id, event.data[:effective_on])
  end

  on OrgGraph::Events::UnitOwnerAdded do |event|
    @units.fetch(event.data[:unit_id]).owner_ids << event.data[:person_id]
    touch(event.data[:unit_id], event.data[:effective_on])
  end

  on OrgGraph::Events::UnitOwnerRemoved do |event|
    @units.fetch(event.data[:unit_id]).owner_ids.delete(event.data[:person_id])
    touch(event.data[:unit_id], event.data[:effective_on])
  end

  on OrgGraph::Events::UnitRenamed do |event|
    @units.fetch(event.data[:unit_id]).name = event.data[:name]
    touch(event.data[:unit_id], event.data[:effective_on])
  end

  # A move into another structure changes the structure it leaves and the one
  # it joins, so neither structure's own rules, nor its retirement, can be
  # dated before the move. Changes to their units answer to the dated rules.
  on OrgGraph::Events::UnitMoved do |event|
    unit = @units.fetch(event.data[:unit_id])
    if event.data[:conversion]
      [ structure_in_force(unit.unit_id), structure_beneath(event.data[:parent_id]) ].compact.each do |changed|
        structure_changed(changed, event.data[:effective_on])
      end
    end
    [ unit.unit_id, unit.parent_id, event.data[:parent_id] ].each { |id| touch(id, event.data[:effective_on]) }
    write_parent(unit.unit_id, event.data[:effective_on], event.data[:parent_id])
  end

  on OrgGraph::Events::UnitRetired do |event|
    unit = @units.fetch(event.data[:unit_id])
    unit.retired = true
    unit.retired_on = event.data[:effective_on]
    @retirements[unit.unit_id] = {
      event_id: event.event_id, succession_id: event.data[:succession_id], provider: event.data[:provider],
      withdrawal: event.data.key?(:withdrawal_id) ? event.data[:withdrawal_id] : UNLINKED
    }
    unit.never_live = event.data[:changed_back_id] == unit.creation_id && event.data[:effective_on] == unit.created_on
    touch(unit.parent_id, event.data[:effective_on], by: event.event_id)
    if unit.never_live
      @unmade[unit.unit_id] = [ unit.creation_id, event.event_id ]
      (parent = @units[unit.parent_id]) && parent.changed_on = standing_changed_on(parent)
    end
  end

  # A reinstatement falls on its retirement's own day and withdraws it, so neither dates the parent's last change.
  on OrgGraph::Events::UnitReinstated do |event|
    unit = @units.fetch(event.data[:unit_id])
    unit.retired = false
    unit.retired_on = nil
    unit.never_live = false
    @unmade.delete(unit.unit_id)
    @retirements.delete(unit.unit_id)
    @reinstated << event.data[:changed_back_id]
    (parent = @units[unit.parent_id]) && parent.changed_on = standing_changed_on(parent)
  end

  on OrgGraph::Events::UnitHandedOver do |event|
    unit = @units.fetch(event.data[:unit_id])
    unit.provider = event.data[:provider]
    unit.external_ref = event.data[:external_ref]
    touch(unit.unit_id, event.data[:effective_on])
  end

  on OrgGraph::Events::UnitSucceeded do |event|
    @successions[event.data[:succession_id]] = event.data.slice(:predecessor_ids, :successor_ids, :effective_on).symbolize_keys
  end


  # The kinds of unit and where each may sit, as the taxonomy now stands.
  #
  # @return [OrgGraph::Taxonomy]
  def taxonomy
    @taxonomy ||= OrgGraph::Taxonomy.new(with_stated_rules(@levels), providers: @level_providers)
  end

  # The unit whose structure governs a unit: the nearest unit above it that
  # declared one. A declaring unit's own type comes from the structure above.
  #
  # @param unit_id [String]
  # @return [String, nil] the declaring unit's id; nil for the top structure
  def structure_in_force(unit_id)
    return if @structures.empty?

    above = @units[unit_id]&.parent_id
    above = @units[above]&.parent_id until above.nil? || @structures.key?(above)
    above
  end

  # @param parent_id [String, nil]
  # @return [String, nil] the declaring unit of the structure a unit placed
  #   beneath the parent joins; nil for the top structure
  def structure_joined_beneath(parent_id) = structure_beneath(parent_id&.to_s&.downcase)

  # @param unit_id [String]
  # @return [String, nil] the declaring unit of the structure a unit moving
  #   away leaves; nil for the organisation's structure
  def structure_left_by(unit_id) = structure_in_force(unit_id.to_s.downcase)

  # @param unit_id [String]
  # @param parent_id [String, nil]
  # @param effective_on [Date, String]
  # @return [Array<String, nil>] the structure a move beneath the parent from
  #   that day holds across a withdrawal of, and the structure above it (nil
  #   for the organisation's); empty when it holds across none
  def structures_held_across(unit_id, parent_id, effective_on)
    unit = @units[unit_id.to_s.downcase] or return []
    on = iso_date(effective_on)
    until_on = @parents.fetch(unit.unit_id, {}).keys.select { it > on }.min
    held = held_across(unit, parent_id&.to_s&.downcase, on, until_on) or return []
    [ held.structure_unit_id, held.above ]
  end

  def move_held(unit_id, parent_id, effective_on)
    unit = @units[unit_id.to_s.downcase] or return
    on = iso_date(effective_on)
    held_across(unit, parent_id, on, @parents.fetch(unit.unit_id, {}).keys.select { it > on }.min)
  end
  private :move_held

  # The rules a move held across a withdrawal answers to on the withdrawn
  # days, the structure above's as they stood on the first of them, and the
  # types among them the command would accept. It checks the withdrawn
  # conversion against these same rules, days and providers.
  #
  # @param unit_id [String]
  # @param parent_id [String, nil]
  # @param effective_on [Date, String]
  # @return [HeldRules, nil] nil when the move holds across no withdrawal
  # @raise [UnreadableHistory] when the structure above stood withdrawn that day too
  def withdrawn_rules_held_across(unit_id, parent_id, effective_on)
    parent_id = parent_id&.to_s&.downcase
    held = move_held(unit_id, parent_id, effective_on) or return
    withdrawn_rules(held, parent_id)
  end

  # The rules a move held across a withdrawal answers to on the declared
  # days, the structure's own as they stood then, and the types among them
  # the command would accept, checked on every declared day as the withdrawn
  # side is. A structure withdrawn today has no rules in the tree today, so
  # these are the only ones that say what its units may become.
  #
  # @param unit_id [String]
  # @param parent_id [String, nil]
  # @param effective_on [Date, String]
  # @return [HeldRules, nil] nil when the move holds across no withdrawal
  # @raise [UnreadableHistory] when the declared days had other rules
  def declared_rules_held_across(unit_id, parent_id, effective_on)
    parent_id = parent_id&.to_s&.downcase
    held = move_held(unit_id, parent_id, effective_on) or return
    ensure_one_rules_each_side!(held)
    held_rules(held.runs.find(&:last).last, parent_id, held, declared: true)
  end

  # As {#withdrawn_rules_held_across}, for a unit created beneath the parent
  # from that day, the rules its withdrawn type is checked against.
  #
  # @param parent_id [String, nil]
  # @param effective_on [Date, String]
  # @return [HeldRules, nil] nil when the creation holds across no withdrawal
  # @raise [UnreadableHistory] when the structure above stood withdrawn that day too
  def withdrawn_rules_held_beneath(parent_id, effective_on)
    parent_id = parent_id&.to_s&.downcase
    return unless parent_id && effective_on && @units.key?(parent_id)

    created = Unit.new(unit_id: SecureRandom.uuid_v7, parent_id:)
    held = held_across(created, parent_id, iso_date(effective_on), nil) or return
    withdrawn_rules(held, parent_id)
  end

  # @param parent_id [String, nil] where a unit would be created
  # @param effective_on [Date, String]
  # @return [Array<String, nil>] as {#structures_held_across}, for a unit created there then
  def structures_held_beneath(parent_id, effective_on)
    parent_id = parent_id&.to_s&.downcase
    return [] unless parent_id && effective_on && @units.key?(parent_id)

    created = Unit.new(unit_id: SecureRandom.uuid_v7, parent_id:)
    held = held_across(created, parent_id, iso_date(effective_on), nil) or return []
    [ held.structure_unit_id, held.above ]
  end

  # @param structure_unit_id [String] a structure's declaring unit
  # @param effective_on [Date, String]
  # @return [String, nil] the structure declared above it that day; nil for the organisation's
  def structure_declared_above(structure_unit_id, effective_on) = structure_above_on(structure_unit_id.to_s.downcase, iso_date(effective_on))

  # @param unit_id [String]
  # @return [OrgGraph::Taxonomy] the types of the structure in force at a unit
  def taxonomy_for(unit_id) = structure_taxonomy(structure_in_force(unit_id), taxonomy)

  # @return [Hash{String => OrgGraph::Taxonomy}] each declared structure, by its declaring unit's id
  def declared_structures = @structures.dup

  # @return [Hash{String => Array}] each type's points as History folds them: [first day, value, event id]
  # @see OrgGraph::Projections::History.kind_points
  def kind_points = OrgGraph::Projections::History.kind_points(@kind_events)

  # A retired unit can't come back over days an HRIS supplied its type, even
  # if the type has since come back to Espalia: the HRIS held it empty then.
  #
  # @param unit_id [String] a retired unit
  # @return [String, nil] why it can't, or nil if Espalia supplied its type
  #   every day from its retirement on
  def supplied_since_retirement_refusal(unit_id)
    unit = @units.fetch(unit_id.to_s.downcase)
    return unless unit.retired

    current = kind_home(unit.level_id) ? [ level_provider(unit.level_id) ] : []
    provider = [ *kind_since_retirement(unit).filter_map { it.last&.fetch(:provider) }, *current ].find { it != ESPALIA }
    return unless provider

    "#{HrisConfig.provider_label(provider)} has supplied #{any_kind_name(unit.level_id)} since #{unit.name}'s retirement, " \
      "so #{unit.name} can't come back"
  end

  # The live units sitting where their kind's rules no longer allow, each
  # judged by the structure in force where it sits. A unit directly beneath a
  # declaring unit sits at the top of that unit's structure.
  #
  # @param rules [OrgGraph::Taxonomy] the top structure's rules
  # @return [Array<Unit>] by name
  def misplaced_units(rules = taxonomy)
    live_units.reject do |unit|
      kinds = structure_taxonomy(structure_in_force(unit.unit_id), rules)
      parent_kind = seated_parent_kind(unit.parent_id)
      parent_kind ? kinds.allows?(unit.level_id, beneath: parent_kind) : kinds.may_be_top?(unit.level_id)
    end.sort_by(&:name)
  end

  # @param unit_id [String]
  # @return [Unit, nil] the unit, live or retired; nil for one the structure doesn't hold
  def unit(unit_id) = @units[unit_id]

  # The types a retired unit's withdrawn structure would bring back that another
  # structure held since, which its change back takes a choice for.
  #
  # @param unit_id [String]
  # @param levels [Array<Hash>] the withdrawal's previous levels
  # @param withdrawal_id [String]
  # @return [Hash{String => String}] each such type's id to its name
  def kinds_held_since_withdrawal(unit_id, levels, withdrawal_id)
    kinds_held_since(withdrawn_shape(levels), @units.fetch(unit_id), withdrawal_id).transform_values(&:first)
  end

  # The date of a unit's last change, the one it can't retire before: its
  # own edits, its owners, and sub-units arriving beneath it or leaving.
  #
  # @param unit_id [String]
  # @return [Date, nil] nil for a unit the structure doesn't hold
  def unit_changed_on(unit_id)
    changed_on = @units[unit_id.to_s.downcase]&.changed_on
    changed_on && Date.iso8601(changed_on.to_s)
  end

  # Why {#remove_level} would refuse a type today, found by running it up to
  # the event it would apply, so a screen offering Remove can't drift from the
  # command. It checks everything before its one apply. Anything but a refusal
  # is a bug, reported rather than read as one.
  #
  # @param level_id [String]
  # @param structure_unit_id [String, nil] the unit whose own structure holds the type
  # @return [String, nil] the refusal; nil when the type can go today
  def removal_refusal(level_id, structure_unit_id: nil)
    @dry_run = true
    catch(:dry_run) { remove_level(level_id, effective_on: today, structure_unit_id:) }
    nil
  rescue StandardError => e
    Rails.error.report(e, handled: true) unless REFUSALS.include?(e.class)
    e.message
  ensure
    remove_instance_variable(:@dry_run)
  end

  # Stops a dry run at the event it would apply, before anything changes.
  def apply(*events)
    throw :dry_run if @dry_run

    events.each do |event|
      @applying = WITHDRAWABLE.include?(event.class) ? event.event_id : nil
      log_change(event) if @applying
      super(event)
      withdraw_traced(@applying) if @applying && event.data[:changed_back_id]
    ensure
      remove_instance_variable(:@applying)
    end
  end


  # @param unit_id [String]
  # @return [String, nil] the event id of the unit's latest retirement, nil while live
  def retirement_id(unit_id) = @retirements.dig(unit_id.to_s.downcase, :event_id)
  private

  def structure_taxonomy(structure_unit_id, top) = structure_unit_id ? @structures.fetch(structure_unit_id) : top

  def define_top_structure(levels, event)
    @taxonomy = nil
    @kinds_change_dates << event.data[:effective_on] if event.data[:effective_on]
    @levels = levels.map { |level| level.slice(:level_id, :name) }
    @level_rules = levels.select { |level| level.key?(:parent_level_ids) }
                         .to_h { |level| [ level[:level_id], level.slice(:parent_level_ids, :top) ] }
    @level_providers = @level_providers.slice(*level_ids(@levels))
    @level_fields = @level_fields.slice(*level_ids(@levels))
    levels.each_with_index do |level, position|
      revise_kind(level[:level_id], event.data[:effective_on]) do |kind|
        { name: level[:name], position:, provider: kind&.fetch(:provider) || ESPALIA, **level.slice(:parent_level_ids, :top) }
      end
    end
    (@kind_timelines.keys - level_ids(@levels)).each { |level_id| revise_kind(level_id, event.data[:effective_on]) { nil } }
  end

  # Withdrawing a structure defines it with no types.
  # Each declared structure keeps its rules by date, nil while it stands
  # withdrawn, so a back-dated change answers to the rules of its day.
  def define_declared_structure(unit_id, levels, effective_on)
    if effective_on
      @structure_changed_on[unit_id] = effective_on.to_s
      @structure_changes[unit_id] = [ effective_on.to_s, [] ]
    end
    if levels.empty?
      [ @structures, @structure_levels ].each { it.delete(unit_id) }
    else
      @structure_levels[unit_id] = levels
      @structures[unit_id] = OrgGraph::Taxonomy.new(levels.map { it.slice(:level_id, :name, :parent_level_ids, :top) })
    end
    points = (@structure_timelines[unit_id] ||= [])
    from = [ effective_on.to_s.presence || "0000-01-01", points.last&.first ].compact.max
    points.reject! { it.first == from }
    points << [ from, @structures[unit_id] ]
  end

  def withdrawal(unit, conversion:, effective_on:, withdrawn_by_id:, changed_back_id: nil)
    OrgGraph::Events::TaxonomyDefined.new(data: {
      levels: [], previous_levels: @structure_levels.fetch(unit.unit_id), structure_unit_id: unit.unit_id, conversion:,
      effective_on:, defined_by_id: withdrawn_by_id, **({ changed_back_id: } if changed_back_id)
    })
  end

  # Rewrites a declared structure's types from the block's edit of them,
  # refused while a type that goes is held on or after the date, or a unit it governs
  # would no longer fit.
  def redefine_structure(unit_id, effective_on:, defined_by_id:)
    unit = live_unit!(require_id(unit_id, "Unit id"))
    old = @structure_levels[unit.unit_id] or raise "#{unit.name} has no structure of its own"
    levels = declared_levels(yield(old), nil, home: unit.unit_id)
    return if levels == old

    governed = governed_by(unit.unit_id)
    on = structure_dated!(unit, governed, effective_on)
    old.reject { level_ids(levels).include?(it[:level_id]) }.each { ensure_no_longer_held!(it, on) }
    held = governed.map(&:level_id).uniq
    converted!(governed, held.zip(held).to_h, into: OrgGraph::Taxonomy.new(levels), label: "#{unit.name}'s structure", on:) do |parent_id|
      parent_id == unit.unit_id ? nil : parent_id
    end
    apply(OrgGraph::Events::TaxonomyDefined.new(data: {
      levels:, previous_levels: old, structure_unit_id: unit.unit_id, effective_on: on, defined_by_id:
    }))
  end

  # The live units a structure at a unit governs: those beneath it, down to
  # and including any that declares a structure of its own.
  def governed_by(unit_id)
    children = live_units.group_by(&:parent_id)
    governed = []
    pending = [ unit_id ]
    while (id = pending.shift)
      children.fetch(id, []).each do |child|
        governed << child
        pending << child.unit_id unless @structures.key?(child.unit_id)
      end
    end
    governed
  end

  def copy_source(copied_from)
    return if copied_from.blank?
    return "top" if copied_from.to_s == "top"

    source = require_id(copied_from, "The structure copied from")
    raise ArgumentError, "No unit has that structure to copy" unless @structures.key?(source)

    source
  end

  # A declared structure's types state their rules, and each type a copy
  # names comes from the structure it copies.
  def declared_levels(levels, copied_from, home: nil)
    levels = Array(levels).map do |level|
      level = level.to_h.symbolize_keys
      { level_id: require_id(level[:level_id], "Level id"), name: require_name(level[:name]),
        parent_level_ids: Array(level[:parent_level_ids]).map { require_id(it, "Parent level id") }.uniq,
        top: level.fetch(:top, true), copied_from_level_id: level[:copied_from_level_id].presence&.then { require_id(it, "Copied level id") } }
    end
    raise ArgumentError, "A structure needs at least one unit type" if levels.empty?

    ids = level_ids(levels)
    raise ArgumentError, "Each unit type needs its own id" unless ids.uniq.size == ids.size
    raise ArgumentError, "Level id is taken" if ids.any? { (found = kind_home(it)) && found != home }
    raise ArgumentError, "Two unit types can't share a name" unless levels.map { it[:name].downcase }.uniq.size == levels.size

    source = copied_from && (copied_from == "top" ? taxonomy : @structures.fetch(copied_from))
    levels.map do |level|
      unknown = level[:parent_level_ids] - ids
      raise ArgumentError, "#{level[:name]} lists a unit type this structure doesn't hold" if unknown.any?
      raise ArgumentError, "Top must be true or false" unless [ true, false ].include?(level[:top])
      if !level[:top] && (level[:parent_level_ids] - [ level[:level_id] ]).empty?
        raise ArgumentError, "A unit type needs somewhere to sit: under another type, or at the top"
      end
      if level[:copied_from_level_id] && !home && !source&.kind(level[:copied_from_level_id])
        raise ArgumentError, "#{level[:name]} copies a unit type the structure copied from doesn't hold"
      end

      level.merge(parent_level_ids: ids & level[:parent_level_ids]).compact
    end.tap { ensure_every_kind_can_sit!(it) }
  end

  def declare_withdrawn_again(unit_id, levels:, kinds:, changed_back_id:, effective_on:, defined_by_id:)
    unit = live_unit!(unit_id)
    levels, = withdrawn_levels!(unit, levels, changed_back_id)
    redeclare(withdrawn_redeclaration!(unit, levels:, kinds:, effective_on:), changed_back_id:, defined_by_id:)
  end

  # Every check on declaring a withdrawn structure again, made before any of
  # its events applies.
  # @return [Hash] what {#redeclare} applies
  def withdrawn_redeclaration!(unit, levels:, kinds:, effective_on:, withdrawn_on: nil, returning: [], renamed: {})
    governed = governed_by(unit.unit_id)
    ensure_all_espalia!(governed, unit)
    kind_of = restored_kinds!(governed, kinds, unit)
    effective_on = structure_dated!(unit, governed, effective_on, withdrawn_on:, returning:)
    into = OrgGraph::Taxonomy.new(levels.map { it.slice(:level_id, :name, :parent_level_ids, :top) })
    ensure_restorable!(governed, kind_of, into:, label: "#{unit.name}'s structure", on: effective_on) do |parent_id|
      parent_id == unit.unit_id ? nil : parent_id
    end
    { unit_id: unit.unit_id, governed:, kind_of:, kinds:, levels:, effective_on:, renamed: }
  end

  def redeclare(redeclaration, changed_back_id:, defined_by_id:)
    redeclaration => { unit_id:, governed:, kind_of:, kinds:, levels:, effective_on:, renamed: }
    apply(OrgGraph::Events::TaxonomyDefined.new(data: {
      levels:, previous_levels: [], structure_unit_id: unit_id, copied_from: nil,
      conversion: restored_conversion(governed, kind_of), effective_on:, defined_by_id:, changed_back_id:
    }.merge(renamed.any? ? { renamed_level_ids: renamed } : {})))
    restore_kinds(governed, kinds, effective_on, defined_by_id)
  end

  # The checks on a withdrawn structure that need nothing of the unit's live
  # place, so a retirement's change back makes them before the unit returns.
  #
  # `held_kinds` is given only by a retirement's change back, which can bring
  # the structure back without a type another structure held since. The
  # choices apply first, so a type another structure still holds can come
  # back under a new id, and every rule of a declared structure judges what
  # comes back.
  # @return [Array(Array<Hash>, Hash{String => String})] the levels, and each type given a new id to that id
  def withdrawn_levels!(unit, levels, withdrawal_id, held_kinds: nil, returning: [])
    raise "#{unit.name} already has its own structure" if @structures.key?(unit.unit_id)
    raise "That isn't a withdrawal of #{unit.name}'s structure" unless @withdrawals.dig(withdrawal_id, :unit_id) == unit.unit_id

    levels = withdrawn_shape(levels)
    held = kinds_held_since(levels, unit, withdrawal_id)
    return [ declared_levels(levels.tap { ensure_kinds_unheld!(held, unit) }, nil, home: unit.unit_id), {} ] if held_kinds.nil?

    choices = held_choices!(held_kinds, levels, held, unit)
    ensure_kinds_unheld!(held.except(*choices.keys), unit, choice: true)
    ensure_none_returning_of!(choices.select { |_, choice| choice == :leave_out }.keys, levels, unit, returning)
    kept, renamed = without_held(levels, choices, unit)
    [ declared_levels(kept, nil, home: unit.unit_id), renamed ]
  end

  def withdrawn_shape(levels)
    Array(levels).map do |level|
      level = level.to_h.symbolize_keys
      level.merge(parent_level_ids: Array(level[:parent_level_ids]), top: level.fetch(:top, true))
    end
  end

  # History keys a type by its id, so an id another structure held after the
  # withdrawal would read as that structure's on the days it held it.
  # @return [Hash{String => Array(String, String)}] each such type's id, its name, and the structure that held it
  def kinds_held_since(levels, unit, withdrawal_id)
    since = @kind_events.drop(@withdrawals.fetch(withdrawal_id).fetch(:write)).to_set(&:event_id)
    points = kind_points
    levels.each_with_object({}) do |level, held|
      _, value, = points.fetch(level[:level_id], []).find do |_, point, event_id|
        since.include?(event_id) && point && point["structure_unit_id"] != unit.unit_id
      end
      held[level[:level_id]] = [ level[:name], value["structure_unit_id"] ] if value
    end
  end

  def ensure_kinds_unheld!(held, unit, choice: false)
    (name, holder), = held.values
    return unless name

    reason = "#{name} was a type of #{structure_label(holder)} after #{unit.name}'s structure was withdrawn"
    raise "#{reason}, so #{unit.name}'s structure can't come back with it" unless choice

    raise "#{reason}. Change it back without #{name}, or with #{name} under a new id"
  end

  HELD_CHOICES = %i[leave_out new_id].freeze

  def held_choices!(held_kinds, levels, held, unit)
    held_kinds.to_h.to_h do |level_id, choice|
      level_id = level_id.to_s
      choice = choice.to_s.to_sym
      raise ArgumentError, "A held type is left out or given a new id" unless HELD_CHOICES.include?(choice)
      level = levels.find { it[:level_id] == level_id }
      raise ArgumentError, "That isn't a type of #{unit.name}'s structure" unless level
      raise "No other structure has held #{level[:name]}, so it comes back as it was" unless held.key?(level_id)

      [ level_id, choice ]
    end
  end

  def ensure_none_returning_of!(level_ids, levels, unit, returning)
    holder = returning.map { @units[it] }.compact.find { level_ids.include?(it.level_id) } or return
    name = levels.find { it[:level_id] == holder.level_id }[:name]
    raise "#{holder.name} comes back in the same change and is a #{name}, so bring #{name} back under a new id instead"
  end

  # A type given a new id keeps its name and rules; one left out is dropped,
  # unless another type sits only beneath it.
  def without_held(levels, choices, unit)
    renamed = choices.select { |_, choice| choice == :new_id }.to_h { |level_id, _| [ level_id, SecureRandom.uuid_v7 ] }
    dropped = choices.select { |_, choice| choice == :leave_out }.keys
    kept = levels.reject { dropped.include?(it[:level_id]) }
    if kept.empty?
      raise "#{levels.first[:name]} is #{unit.name}'s structure's only type, so bring it back under a new id instead"
    end

    kept = kept.map do |level|
      parents = level[:parent_level_ids] - dropped
      if !level[:top] && (parents - [ level[:level_id] ]).empty?
        above = levels.find { dropped.include?(it[:level_id]) && level[:parent_level_ids].include?(it[:level_id]) }
        raise "#{level[:name]} sits only beneath #{above[:name]}, so bring #{above[:name]} back under a new id instead"
      end
      level.merge(level_id: renamed.fetch(level[:level_id], level[:level_id]),
                  parent_level_ids: parents.map { renamed.fetch(it, it) })
    end
    if (stuck = unseated(kept))
      names = levels.select { dropped.include?(it[:level_id]) }.map { it[:name] }
      raise "#{stuck[:name]} would have nowhere to sit without #{names.to_sentence}, so bring #{names.first} back under a new id instead"
    end
    [ kept, renamed ]
  end

  # A unit of a type its structure brought back under a new id returns as that
  # type, following each later return under another id to the one it holds now.
  def returning_kind(unit)
    structure_unit_id = structure_joined_beneath(unit.parent_id)
    rules = kinds_at(structure_unit_id)
    return unit.level_id if rules.kind(unit.level_id)

    renames_of(structure_unit_id, unit.level_id).reverse.find { rules.kind(it) } || unit.level_id
  end

  # Each id a returning unit takes on its way to `level_id`, with the day it takes
  # it: the day that id began, or the return itself if that is later. Ids that
  # began on or before the return collapse into the last of them.
  def retypes(unit, level_id, on)
    return [] if level_id == unit.level_id

    renamed_from(structure_joined_beneath(unit.parent_id), level_id).take_while { it != unit.level_id }
                                                                     .map { [ it, [ on, @renamed_on.fetch(it, on) ].max ] }
                                                                     .uniq(&:last).reverse
  end

  # Each id a structure brought a type back under, in order, stopping should the ids ever loop.
  def renames_of(structure_unit_id, level_id)
    renames = @renamed_level_ids.fetch(structure_unit_id, {})
    seen = Set[level_id]
    [].tap { |chain| chain << (level_id = renames[level_id]) while renames[level_id] && seen.add?(renames[level_id]) }
  end

  # The ids a type took on its way to `level_id`, latest first, ending at `level_id` itself.
  def renamed_from(structure_unit_id, level_id)
    previous = @renamed_level_ids.fetch(structure_unit_id, {}).invert
    seen = Set[level_id]
    [ level_id ].tap { |chain| chain << (level_id = previous[level_id]) while previous[level_id] && seen.add?(previous[level_id]) }
  end

  # The id a unit returning as `returning_as` holds on a day: the latest of the ids
  # its type was brought back under that had begun by then.
  def returned_as_on(structure_unit_id, returning_as, day)
    return unless returning_as

    renamed_from(structure_unit_id, returning_as).find { @renamed_on.key?(it) && day >= @renamed_on[it] }
  end

  # A structure changes on a day no later than today, unless it is the day a
  # withdrawal took that is going back. It changes no earlier than its own
  # last change, the declaring unit's last change of type, or the last change
  # to any unit it governs: a unit's arrival, move or change of type, or the
  # end of one that sat beneath.
  def structure_dated!(unit, governed, effective_on, withdrawn_on: nil, returning: [])
    on = iso_date(effective_on)
    # A retirement dated after today withdrew its structure on that day, so its change back declares it then.
    raise "A structure can't change after today. Date it today or earlier" if on > today && on != withdrawn_on
    raise "#{unit.name} was created on #{unit.created_on}, so date this then or later" if on < unit.created_on
    if (last = @structure_changed_on[unit.unit_id]) && on < last
      raise "#{unit.name}'s structure last changed on #{last}, so date this then or later"
    end

    day, changed = last_change_after(on, governed, retyped: unit, returning:)
    raise "#{changed.name} changed on #{day}, so date this then or later" if changed

    on
  end

  # The latest change after `on` to any of `units`: its arrival, a move or a
  # change of type, or the end of a unit that sat beneath one of them. Of
  # `retyped`, only a change of type counts. A placement that ended with the
  # retirement of a unit in `returning` resumes in the same write, so it
  # doesn't count.
  # @return [Array(String, Unit), nil] the day and the unit changed
  def last_change_after(on, units, retyped: nil, returning: [])
    changes = units.reject(&:never_live).flat_map do |child|
      [ child.created_on, *@parents.fetch(child.unit_id, {}).keys, *@unit_kinds.fetch(child.unit_id, {}).keys ].map { [ it, child ] }
    end
    changes += @unit_kinds.fetch(retyped.unit_id, {}).keys.map { [ it, retyped ] } if retyped
    beneath = [ retyped, *units ].compact.map(&:unit_id)
    changes += placements_ended_after(on).select { beneath.include?(it.parent_id) && !resumes?(it, returning) }
                                         .map { [ it.until_on, it.unit ] }
    changes.select { |changed_on, _| changed_on > on }.max_by { |changed_on, child| [ changed_on, child.name ] }
  end

  # retirable_unit! keeps a parent's retirement on or after every change beneath it, so the date can't differ today; it guards a loosening.
  def resumes?(placement, returning)
    unit = placement.unit
    returning.include?(unit.unit_id) && unit.retired_on && placement.until_on == (Date.iso8601(unit.retired_on) + 1).iso8601
  end

  # Checks a conversion against the units it covers and the structure they
  # move into, and keeps only the types they hold. The block gives the parent
  # whose type a unit answers to, nil for one at the top of the structure.
  def converted!(governed, conversion, into:, label:, on:)
    conversion = conversion_pairs!(conversion)
    unknown = conversion.values.uniq.reject { into.kind(it) }
    raise ArgumentError, "The conversion names a unit type #{label} doesn't hold" if unknown.any?

    if (mirrored = conversion.values.uniq.find { level_provider(it) != ESPALIA })
      raise "#{any_kind_name(mirrored)} comes from #{HrisConfig.provider_label(level_provider(mirrored))}, so no unit here can change to it"
    end
    ensure_espalia_since!(conversion.values.uniq, on)

    missing = governed.map(&:level_id).uniq - conversion.keys
    raise "Say what #{missing.map { any_kind_name(it) }.sort.to_sentence} units become" if missing.any?

    ensure_fits!(governed, into:, label:, kind_of: ->(child) { conversion.fetch(child.level_id) }) { yield(it) }
    conversion.slice(*governed.map(&:level_id).uniq)
  end

  def conversion_pairs!(conversion)
    pairs = conversion.to_h.map { |from, to| [ require_id(from, "Converted level id"), require_id(to, "Converted level id") ] }
    if (clash = pairs.group_by(&:first).find { |_, given| given.map(&:last).uniq.size > 1 })
      raise ArgumentError, "The conversion says two things #{any_kind_name(clash.first)} units become"
    end

    pairs.to_h
  end

  # Checks that each unit, at the type `kind_of` gives it, may sit where it
  # does in `into`. The block gives the parent whose type a unit answers to.
  def ensure_fits!(governed, into:, label:, kind_of:, parent_kind_of: ->(id) { @units[id].level_id })
    converting = governed.to_h { [ it.unit_id, it ] }
    misfits = governed.filter_map do |child|
      kind = kind_of.(child)
      parent_id = yield(child.parent_id)
      parent_kind = parent_id && (converting.key?(parent_id) ? kind_of.(converting[parent_id]) : parent_kind_of.(parent_id))
      next if parent_kind ? into.allows?(kind, beneath: parent_kind) : into.may_be_top?(kind)

      where = parent_kind ? "under #{into.kind(parent_kind)&.name || any_kind_name(parent_kind)}" : "at the top"
      "#{child.name} (#{into.kind(kind).name} #{where})"
    end
    raise "These units wouldn't fit #{label}: #{misfits.sort.join(', ')}" if misfits.any?
  end

  # Every structure keeps dated rules, so a conversion into one must fit on
  # its date and on every later change to them.
  def ensure_converted_since!(governed, conversion, from, structure_unit_id: nil)
    ensure_fits_since!(conversion.values.uniq, from, structure_unit_id:) do |rules, label|
      converted!(governed, conversion, into: rules, label:, on: from, &:itself)
    end
  end

  # Yields a structure's rules on `from` and on each later change to any
  # structure's, once each type in `targets` exists on that day.
  def ensure_fits_since!(targets, from, structure_unit_id: nil)
    days = [ from, *rule_days.select { it > from } ].uniq.sort
    ensure_ruled_from_above!(structure_unit_id, days)
    days.each do |day|
      rules = dated_rules(structure_unit_id, day)
      if (absent = targets.find { !rules.kind(it) })
        raise "#{any_kind_name(absent)} begins on #{kind_begins_on(absent, structure_unit_id, day)}, so date this then or later"
      end

      yield rules, "#{structure_unit_id ? structure_label(structure_unit_id) : 'the structure'} on #{day}"
    end
  end

  def kind_begins_on(level_id, structure_unit_id, from)
    [ from, *rule_days.select { it > from } ].uniq.sort.find { dated_rules(structure_unit_id, it).kind(level_id) }
  end

  # Every unit governed now must be one the change being reversed retyped.
  # @return [Proc] each unit's type to go back to
  def ensure_all_espalia!(governed, unit)
    return unless (mirrored = governed.find { it.provider != ESPALIA })

    raise "#{mirrored.name} comes from #{HrisConfig.provider_label(mirrored.provider)}, so #{unit.name} can't have a structure of its own over it"
  end

  def restored_kinds!(governed, kinds, unit)
    kinds = kinds.to_h.transform_keys(&:to_s)
    joined = governed.reject { kinds.key?(it.unit_id) }
    if joined.any?
      raise "#{joined.map(&:name).sort.to_sentence} joined #{unit.name}'s units since, so " \
            "#{joined.one? ? 'it has' : 'they have'} no type to go back to"
    end
    left = kinds.keys - governed.map(&:unit_id)
    raise "#{left.map { @units[it]&.name || it }.sort.to_sentence} no longer sits beneath #{unit.name}" if left.any?

    ->(child) { kinds.fetch(child.unit_id)[:level_id] }
  end

  def ensure_restorable!(governed, kind_of, into:, label:, on:, &)
    targets = governed.map(&kind_of).uniq
    raise "A unit here would go back to a type #{label} no longer holds" unless targets.all? { into.kind(it) }
    if (mirrored = targets.find { level_provider(it) != ESPALIA })
      raise "#{any_kind_name(mirrored)} comes from #{HrisConfig.provider_label(level_provider(mirrored))}, so no unit here can change to it"
    end
    ensure_espalia_since!(targets, on)

    ensure_fits!(governed, into:, label:, kind_of:, &)
  end

  # The types that went back whole, for the record: one that split, as two
  # types made one come apart again, has no single answer.
  def restored_conversion(governed, kind_of)
    governed.group_by(&:level_id).filter_map do |from, units|
      targets = units.map(&kind_of).uniq
      [ from, targets.first ] if targets.one?
    end.to_h
  end

  def restore_kinds(governed, kinds, effective_on, changed_by_id)
    kinds = kinds.to_h.transform_keys(&:to_s)
    governed.each do |child|
      kind = kinds.fetch(child.unit_id)
      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: child.unit_id, level_id: kind[:level_id], previous_level_id: child.level_id,
        provider: child.provider, effective_on:, kind_changed_by_id: changed_by_id, changed_back_id: kind[:changed_back_id]
      }))
    end
  end

  def apply_conversion(governed, conversion, effective_on, changed_by_id)
    governed.each do |child|
      next if conversion[child.level_id] == child.level_id

      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: child.unit_id, level_id: conversion.fetch(child.level_id), previous_level_id: child.level_id,
        provider: child.provider, effective_on:, kind_changed_by_id: changed_by_id
      }))
    end
  end

  # The structure a unit placed beneath a parent joins: the parent's own when
  # it declares one, else the one in force at the parent.
  def structure_beneath(parent_id)
    return if parent_id.nil? || @structures.empty?

    @structures.key?(parent_id) ? parent_id : structure_in_force(parent_id)
  end

  # A placement a later move ends on or before a structure's first declaration
  # never sat in it, so the structure above governs the days it holds.
  def structure_beneath_while_held(parent_id, until_on)
    structure_unit_id = structure_beneath(parent_id)
    while until_on && (first = first_declared_on(structure_unit_id)) && until_on <= first
      structure_unit_id = structure_in_force(structure_unit_id)
    end
    structure_unit_id
  end

  # The kind a unit beneath a parent answers to; nil at the top of its
  # structure, which is where a declaring unit's sub-units sit.
  def seated_parent_kind(parent_id)
    parent_id && !@structures.key?(parent_id) ? @units[parent_id]&.level_id : nil
  end

  def kinds_at(structure_unit_id) = structure_taxonomy(structure_unit_id, taxonomy)

  # :top for a type of the top structure, the declaring unit's id for a
  # declared one's, and nil for a type no structure holds. Each structure's
  # types have ids of their own, so a type names its structure.
  def kind_home(level_id)
    return :top if level_index(level_id)

    @structures.find { |_, kinds| kinds.kind(level_id) }&.first
  end

  def kind_position(level_id)
    home = kind_home(level_id)
    home == :top ? level_index(level_id) : (@structures[home]&.kinds&.index { it.id == level_id } || 0)
  end

  def structure_label(structure_unit_id)
    structure_unit_id ? "#{@units[structure_unit_id].name}'s structure" : "the organisation's structure"
  end

  # A unit keeps the structure it sits in: moving one across a boundary
  # changes its types, so the move must say what each becomes.
  def ensure_same_structure!(unit, parent_id, on:, until_on: nil)
    from = structure_in_force(unit.unit_id)
    to = structure_beneath_while_held(parent_id, until_on)
    return if from == to

    ensure_declared_by!(structure_beneath(parent_id), on) unless to == structure_beneath(parent_id)

    raise "Moving #{unit.name} out of #{structure_label(from)} into #{structure_label(to)} changes its type, " \
          "so say what each type it moves becomes"
  end

  # Moves a unit from one structure into another, and changes it and every
  # unit beneath it to the type the conversion names, in the same change. Each
  # keeps its id, owners, members and history. A unit with a structure of its
  # own takes a type like any other, and its structure goes with it, nested in
  # the one it joins.
  #
  # @raise [ArgumentError, RuntimeError] naming what doesn't fit
  def move_across_structures(unit, parent_id, conversion, effective_on:, moved_by_id:, until_on: nil)
    live_unit!(parent_id, role: :parent) if parent_id
    into = structure_beneath_while_held(parent_id, until_on)
    from = structure_in_force(unit.unit_id)
    raise "A unit can't move beneath itself or a unit below it" if parent_id && loops?(unit.unit_id, parent_id, from: effective_on)
    raise "#{unit.name} stays in #{structure_label(from)}, so the move takes no conversion" if into == from
    # The command handler checks the right to change today's structure beneath
    # the parent, so a conversion can't join one above it instead.
    ensure_declared_by!(structure_beneath(parent_id), effective_on) unless into == structure_beneath(parent_id)

    moved = @structures.key?(unit.unit_id) ? [ unit ] : [ unit, *governed_by(unit.unit_id) ]
    ensure_movable_across!(moved, into)
    on = moved_across_dated!(moved, parent_id, from, into, effective_on)
    seated = parent_id == into ? nil : parent_id
    seat = ->(above_id) { above_id == unit.parent_id ? seated : above_id }
    ensure_not_withdrawn_since!(parent_id, on)
    conversion = converted_since!(moved, conversion, on, into:, &seat)

    apply(OrgGraph::Events::UnitMoved.new(data: {
      unit_id: unit.unit_id, parent_id:, previous_parent_id: unit.parent_id, provider: unit.provider,
      effective_on: on, moved_by_id:, conversion:, structure_left_id: from, structure_joined_id: into
    }))
    apply_conversion(moved, conversion, on, moved_by_id)
  end

  # A structure keeps dated rules, so a conversion into it must fit on the
  # move's date and on every later change to them, today's included.
  def converted_since!(moved, conversion, on, into:, &seat)
    held = kinds_at(into)
    conversion = conversion_pairs!(conversion)
    raise ArgumentError, "The conversion names a unit type #{structure_label(into)} doesn't hold" unless conversion.values.all? { held.kind(it) }

    conversion = conversion.slice(*moved.map(&:level_id))
    targets = conversion.values.uniq
    checked = nil
    ensure_fits_since!(targets, on, structure_unit_id: into) { |rules, label| checked = converted!(moved, conversion, into: rules, label:, on:, &seat) }
    checked
  end

  # A unit an HRIS supplies keeps the HRIS's type, so only Espalia's convert.
  def ensure_movable_across!(moved, into)
    return unless (supplied = moved.find { it.provider != ESPALIA })

    raise "#{HrisConfig.provider_label(supplied.provider)} supplies #{supplied.name}, so it can't move into #{structure_label(into)}"
  end

  # Moves a unit beneath a parent whose structure was withdrawn, or declared
  # again, on a day the move holds. Each run of days takes the rules in force
  # then: the structure's own while it stood declared, with the unit at its
  # top or beneath the parent there, and the rules above it while it stood
  # withdrawn, with the unit beneath the parent. `conversion` gives each type
  # its type on the declared days and `withdrawn_conversion` on the withdrawn
  # ones, where a type the rules above hold may stay as it is.
  def move_held_across(unit, parent_id, held, conversion, withdrawn_conversion, on:, moved_by_id:)
    live_unit!(parent_id, role: :parent)
    raise "A unit can't move beneath itself or a unit below it" if loops?(unit.unit_id, parent_id, from: on)

    moved = @structures.key?(unit.unit_id) ? [ unit ] : [ unit, *governed_by(unit.unit_id) ]
    from = structure_in_force(unit.unit_id)
    ensure_movable_across!(moved, held.structure_unit_id)
    held_across_dated!(moved, parent_id, from, on)
    ensure_one_rules_each_side!(held)
    types = moved.map(&:level_id).uniq
    declared = held_conversion!(conversion, types, held, declared: true)
    withdrawn = held_conversion!(withdrawn_conversion, types, held, declared: false)
    ensure_fits_held!(moved, parent_id, held, declared:, withdrawn:)
    write_held_move(moved, parent_id, from, held, on:, moved_by_id:, declared:, withdrawn:)
  end

  # A unit created beneath a structure, dated before a day it was withdrawn
  # or declared again, takes each set of rules on the days it was in force,
  # as a move held across one does: level_id while the structure stood
  # declared, withdrawn_level_id while it stood withdrawn. The creation and
  # each change of type are one write, and the type changes name the creation.
  # Nil when the days span a withdrawal {#held_across} won't take, which the
  # checks of a creation with no withdrawn type refuse, naming the day.
  def create_held_across(unit_id, name, level_id, withdrawn_level_id, parent_id:, on:, created_by_id:)
    # The checks key each side's type by the unit's current type; a new unit has none, so its own id stands in.
    created = Unit.new(unit_id:, name:, parent_id:, level_id: unit_id, provider: ESPALIA, owner_ids: Set.new)
    parent = parent_id && live_unit!(parent_id, role: :parent)
    unless (held = held_across(created, parent_id, on, nil))
      return if parent && structure_withdrawn_within?(parent_id, on, nil)

      raise "#{name} stays in one set of rules, so the creation takes no withdrawn type"
    end
    raise "A unit created across a withdrawal can't be dated after today" if on > today
    raise "The parent unit was created on #{parent.created_on}" if on < parent.created_on

    ensure_one_rules_each_side!(held, change: "creation")
    types = { true => held_type!(level_id, held, declared: true), false => held_type!(withdrawn_level_id, held, declared: false) }
    ensure_fits_held!([ created ], parent_id, held, declared: { unit_id => types[true] }, withdrawn: { unit_id => types[false] })
    write_held_creation(created, held, types, on:, created_by_id:)
  end

  # The structure nearest the parent that was withdrawn, or declared again,
  # on a day a move beneath it holds, with the runs of days it stood declared
  # (with their rules) or withdrawn (nil). Nil when nothing between moved in
  # those days and the unit didn't already sit beneath it; the other checks
  # judge those.
  def held_across(unit, parent_id, on, until_on)
    return if parent_id.nil? || @structure_timelines.empty?

    ending = [ until_on, (Date.iso8601(today) + 1).iso8601 ].compact.min
    within = ->(day) { day > on && day < ending }
    path = []
    id = parent_id
    while id && !path.include?(id)
      path << id
      points = @structure_timelines.fetch(id, [])
      if points.any? { within.(it.first) }
        start = points.select { it.first <= on }.last or return
        runs = [ [ on, start.last ], *points.select { within.(it.first) } ]
        return if runs.all?(&:last) || runs.none?(&:last)
        return if path.any? { @parents.fetch(it, {}).keys.any?(&within) }
        return if runs.any? { beneath_on?(unit.unit_id, id, it.first) }

        above = structure_above_on(id, on)
        return HeldAcross.new(structure_unit_id: id, above:, above_changed_on: changed_above_on(id, above, on, within), runs:, ending:)
      end
      return if declared_on?(id, on)

      id = parent_on(id, on)
    end
    nil
  end

  # Whether a structure above the parent was declared, withdrawn or declared
  # again on a day the move holds. A move held across one that {#held_across} won't
  # take is left to the checks a move has without a withdrawn conversion,
  # which name the day. A redefinition alone withdraws nothing.
  def structure_withdrawn_within?(parent_id, on, until_on)
    ending = [ until_on, (Date.iso8601(today) + 1).iso8601 ].compact.min
    seen = []
    id = parent_id
    while id && !seen.include?(id)
      points = [ [ nil, nil ], *@structure_timelines.fetch(id, []) ]
      return true if points.each_cons(2).any? { |before, point| point.first > on && point.first < ending && before.last.nil? != point.last.nil? }
      return false if declared_on?(id, on)

      seen << id
      id = parent_on(id, on)
    end
    false
  end

  # The structure a declaring unit sat in on a day, by the tree as it stood then.
  def structure_above_on(structure_unit_id, day)
    seen = [ structure_unit_id ]
    id = structure_unit_id
    while (id = parent_on(id, day)) && !seen.include?(id)
      return id if declared_on?(id, day)

      seen << id
    end
    nil
  end

  # The first day within the span that a unit between the declaring unit and
  # the structure above moved, or one of them or that structure was declared,
  # withdrawn or redefined: the rules the withdrawn days answer to may change
  # then. Changes above that structure leave its rules as they are.
  def changed_above_on(structure_unit_id, above, on, within)
    seen = [ structure_unit_id ]
    id = structure_unit_id
    days = []
    while (id = parent_on(id, on)) && !seen.include?(id)
      days.concat(@structure_timelines.fetch(id, []).map(&:first))
      break if id == above

      days.concat(@parents.fetch(id, {}).keys)
      seen << id
    end
    days.select(&within).min
  end

  # As {#moved_across_dated!}, less the parent's changes of type: the
  # withdrawals the move holds across retyped it, and each day reads the type
  # it held then.
  def held_across_dated!(moved, parent_id, from, on)
    raise "A move into another structure can't be dated after today" if on > today

    parent = @units[parent_id]
    raise "The parent unit was created on #{parent.created_on}" if on < parent.created_on
    if (moved_on = @parents.fetch(parent_id, {}).keys.select { it > on }.max)
      raise "#{parent.name} last changed on #{moved_on}, so date the move then or later"
    end

    ensure_joined!(moved.first.unit_id, from, on)
    ensure_unchanged_since!(moved, on)
  end

  # One conversion says what each type becomes on its side, so every run of
  # that side must answer to the same rules.
  def ensure_one_rules_each_side!(held, change: "move")
    declared = held.runs.select(&:last)
    if (other = declared.find { it.last.kinds != declared.first.last.kinds })
      raise UnreadableHistory, "#{structure_label(held.structure_unit_id).upcase_first} had other rules from #{other.first}, " \
            "so date the #{change} then or later"
    end

    days = withdrawn_days(held).select { held.above_changed_on.nil? || it < held.above_changed_on }
    first = days.any? && dated_rules(held.above, days.first).kinds
    changed = days.find { dated_rules(held.above, it).kinds != first } || held.above_changed_on
    return unless changed

    raise UnreadableHistory, "The rules above #{structure_label(held.structure_unit_id)} changed on #{changed}, " \
          "so date the #{change} then or later"
  end

  # Each type held in the moved subtree, to the type it takes on one side.
  def held_conversion!(conversion, types, held, declared:)
    structure_unit_id = declared ? held.structure_unit_id : held.above
    rules = declared ? held.runs.find(&:last).last : dated_rules(held.above, withdrawn_days(held).first)
    pairs = conversion.nil? ? {} : conversion_pairs!(conversion)
    if pairs.values.any? { !rules.kind(it) }
      raise ArgumentError, "The #{'withdrawn ' unless declared}conversion names a unit type #{structure_label(structure_unit_id)} doesn't hold"
    end
    if (mirrored = pairs.find { |from, to| from != to && level_provider(to) != ESPALIA }&.last)
      raise "#{any_kind_name(mirrored)} comes from #{HrisConfig.provider_label(level_provider(mirrored))}, so no unit here can change to it"
    end
    held_runs(held).select { it.last.present? == declared }.each do |start, ending, _|
      pairs.each do |from, to|
        next if from == to

        supplier, day = supplied_otherwise(to, ESPALIA, from: start, before: ending)
        raise "#{any_kind_name(to)} came from #{HrisConfig.provider_label(supplier)} on #{day}, so no unit here can change to it" if day
      end
    end

    pairs = types.select { rules.kind(it) }.to_h { [ it, it ] }.merge(pairs) unless declared
    missing = types - pairs.keys
    return pairs.slice(*types) if missing.empty?

    run = held.runs.find { it.last.present? == declared }
    raise "Say what #{missing.map { any_kind_name(it) }.sort.to_sentence} units become while #{structure_label(held.structure_unit_id)} " \
          "stood #{declared ? 'declared' : 'withdrawn'}, from #{run.first}"
  end

  # The type a created unit takes on one side, which that side's rules must hold.
  def held_type!(level_id, held, declared:)
    structure_unit_id = declared ? held.structure_unit_id : held.above
    rules = declared ? held.runs.find(&:last).last : dated_rules(held.above, withdrawn_days(held).first)
    name = held.runs.filter_map { it.last&.kind(level_id)&.name }.first || any_kind_name(level_id)
    raise "#{name} isn't a unit type of #{structure_label(structure_unit_id)}" unless rules.kind(level_id)
    if level_provider(level_id) != ESPALIA
      raise "#{HrisConfig.provider_label(level_provider(level_id))} supplies #{name} units, so no unit here can take it"
    end
    held_runs(held).select { it.last.present? == declared }.each do |start, ending, _|
      if (supplier, day = supplied_otherwise(level_id, ESPALIA, from: start, before: ending))
        raise "#{HrisConfig.provider_label(supplier)} supplied #{name} units on #{day}, so no unit here can take it"
      end
    end

    level_id
  end

  # Each day of each run, by that day's rules and the type the parent held then.
  def ensure_fits_held!(moved, parent_id, held, declared:, withdrawn:)
    unit = moved.first
    held_runs(held).each do |start, ending, rules|
      conversion = rules ? declared : withdrawn
      seated = rules && parent_id == held.structure_unit_id ? nil : parent_id
      days = [ start, *[ *rule_days, *kind_change_days(parent_id) ].select { it > start && it < ending } ].uniq.sort
      days.each do |day|
        ensure_fits!(moved, into: rules || dated_rules(held.above, day),
                            label: "#{structure_label(rules ? held.structure_unit_id : held.above)} on #{day}",
                            kind_of: ->(child) { conversion.fetch(child.level_id) },
                            parent_kind_of: ->(id) { kind_on(id, day) }) { it == unit.parent_id ? seated : it }
      end
    end
  end

  def write_held_move(moved, parent_id, from, held, on:, moved_by_id:, declared:, withdrawn:)
    unit = moved.first
    starts_declared = held.runs.first.last.present?
    move = OrgGraph::Events::UnitMoved.new(data: {
      unit_id: unit.unit_id, parent_id:, previous_parent_id: unit.parent_id, provider: unit.provider, effective_on: on, moved_by_id:,
      conversion: starts_declared ? declared : withdrawn, structure_left_id: from,
      structure_joined_id: held.structure_unit_id
    })
    apply(move)
    held_types = moved.to_h { [ it, it.level_id ] }
    previous = held_types.transform_keys(&:unit_id)
    held.runs.each do |start, rules|
      held_types.each do |child, type|
        level_id = (rules ? declared : withdrawn).fetch(type)
        next if previous[child.unit_id] == level_id

        apply(OrgGraph::Events::UnitKindChanged.new(data: {
          unit_id: child.unit_id, level_id:, previous_level_id: previous[child.unit_id], provider: child.provider,
          effective_on: start, kind_changed_by_id: moved_by_id, move_id: move.event_id
        }))
        previous[child.unit_id] = level_id
      end
    end
  end

  def write_held_creation(created, held, types, on:, created_by_id:)
    level_id = types[held.runs.first.last.present?]
    creation = OrgGraph::Events::UnitCreated.new(data: {
      unit_id: created.unit_id, name: created.name, parent_id: created.parent_id, level_id:, provider: ESPALIA,
      external_ref: nil, effective_on: on, created_by_id:, structure_held_across_id: held.structure_unit_id
    })
    apply(creation)
    held.runs.drop(1).each do |start, rules|
      next if types[rules.present?] == level_id

      apply(OrgGraph::Events::UnitKindChanged.new(data: {
        unit_id: created.unit_id, level_id: types[rules.present?], previous_level_id: level_id, provider: ESPALIA,
        effective_on: start, kind_changed_by_id: created_by_id, created_id: creation.event_id
      }))
      level_id = types[rules.present?]
    end
    creation
  end

  # Each unit's type changes, oldest first. A unit the move didn't retype keeps its type.
  def held_kinds!(moved, kinds, unit)
    kinds = kinds.to_h.transform_keys(&:to_s).transform_values do |changes|
      changes.map { it.to_h.symbolize_keys.merge(effective_on: iso_date(it.to_h.symbolize_keys[:effective_on])) }.sort_by { it[:effective_on] }
    end
    left = kinds.keys - moved.map(&:unit_id)
    raise "#{left.map { @units[it]&.name || it }.sort.to_sentence} no longer sits beneath #{unit.name}" if left.any?

    kinds
  end

  # As {#moved_across_dated!}, less the type changes being undone: the parent
  # hasn't changed since, and nothing that moved has, but for those.
  def held_back_dated!(moved, parent_id, into, on, kinds)
    if (parent = parent_id && @units[parent_id])
      raise "The parent unit was created on #{parent.created_on}" if on < parent.created_on

      entered = parent_id == into ? [] : [ *standing_moves(parent_id), *standing_retypes(parent_id) ]
      raise "#{parent.name} changed on #{entered.max}, so change that back first" if entered.any? { it > on }
    end
    ensure_joined!(parent_id, into, on)
    ensure_declared_by!(into, on)
    undone = ->(id) { kinds.fetch(id, []).map { it[:effective_on] } }
    changes = moved.flat_map do |child|
      [ child.created_on, *standing_moves(child.unit_id), *(standing_retypes(child.unit_id) - undone.(child.unit_id)) ].map { [ it, child ] }
    end
    moved_ids = moved.to_set(&:unit_id)
    changes += placements_ended_after(on).select { moved_ids.include?(it.parent_id) }.select do |placement|
      day = placement.until_on
      retired_through?(placement) || moved_on?(placement.unit.unit_id, day) ||
        [ placement.parent_id, placement.unit.unit_id ].any? { retyped_on?(it, day) && undone.(it).exclude?(day) }
    end.map { [ it.until_on, it.unit ] }
    day, changed = changes.select { |changed_on, _| changed_on > on }.max_by { |changed_on, child| [ changed_on, child.name ] }
    raise "#{changed.name} changed on #{day}, so change that back first" if changed
  end

  # The days a unit's parent, or its type, took a new value. A change changed
  # back keeps its day in the timeline with the value it replaced, so it no longer counts.
  def standing_moves(unit_id) = @parents.fetch(unit_id, {}).keys.select { moved_on?(unit_id, it) }

  def standing_retypes(unit_id) = @unit_kinds.fetch(unit_id, {}).keys.select { retyped_on?(unit_id, it) }

  def moved_on?(unit_id, day) = parent_on(unit_id, day) != parent_on(unit_id, (Date.iso8601(day) - 1).iso8601)

  def retyped_on?(unit_id, day) = kind_on(unit_id, day) != kind_on(unit_id, (Date.iso8601(day) - 1).iso8601)

  def retired_through?(placement)
    retired_on = placement.unit.retired_on
    retired_on.present? && placement.until_on == (Date.iso8601(retired_on) + 1).iso8601
  end

  # Each run as its first day, the day after its last, and its rules.
  def held_runs(held)
    held.runs.each_with_index.map { |(start, rules), index| [ start, held.runs[index + 1]&.first || held.ending, rules ] }
  end

  def withdrawn_rules(held, parent_id) = held_rules(dated_rules(held.above, withdrawn_days(held).first), parent_id, held, declared: false)

  def held_rules(rules, parent_id, held, declared:)
    kind_ids = rules.kinds.map(&:id)
    HeldRules.new(rules:, changeable_kind_ids: kind_ids.select { level_provider(it) == ESPALIA },
                  fitting_kind_ids: kind_ids.select { fits_every_held_day?(it, parent_id, held, declared:) })
  end

  # The days {#ensure_fits_held!} checks one side's runs on. A declared run
  # judges by its own rules, with the structure's unit as the top of them.
  def fits_every_held_day?(kind_id, parent_id, held, declared:)
    held_runs(held).select { it.last.present? == declared }.all? do |start, ending, run_rules|
      [ start, *[ *rule_days, *kind_change_days(parent_id) ].select { it > start && it < ending } ].all? do |day|
        rules = run_rules || dated_rules(held.above, day)
        seated = parent_id unless run_rules && parent_id == held.structure_unit_id
        seated ? rules.allows?(kind_id, beneath: kind_on(seated, day)) : rules.may_be_top?(kind_id)
      end
    end
  end

  def withdrawn_days(held)
    held_runs(held).reject(&:last).flat_map { |start, ending, _| [ start, *rule_days.select { it > start && it < ending } ] }.uniq.sort
  end

  # The move can't predate the unit joining the structure it leaves, the
  # parent joining the one it enters, or a change to any unit it moves.
  def moved_across_dated!(moved, parent_id, from, into, effective_on)
    on = iso_date(effective_on)
    raise "A move into another structure can't be dated after today" if on > today

    if (parent = parent_id && @units[parent_id])
      raise "The parent unit was created on #{parent.created_on}" if on < parent.created_on

      entered = parent_id == into ? [] : [ *@parents.fetch(parent_id, {}).keys, *@unit_kinds.fetch(parent_id, {}).keys ]
      raise "#{parent.name} last changed on #{entered.max}, so date the move then or later" if entered.any? { it > on }
    end
    ensure_joined!(moved.first.unit_id, from, on)
    ensure_joined!(parent_id, into, on)
    ensure_declared_by!(into, on)
    ensure_unchanged_since!(moved, on)
    on
  end

  def ensure_unchanged_since!(moved, on)
    day, changed = last_change_after(on, moved)
    if (later = moved.select { it.changed_on > (day || on) }.max_by { [ it.changed_on, it.name ] })
      day, changed = later.changed_on, later
    end
    raise "#{changed.name} changed on #{day}, so date the move then or later" if changed
  end

  # A merge retires its predecessors into one successor and moves only
  # memberships, so no unit changes type and it may cross structures
  # ([#521](https://github.com/espaliahq/espalia/issues/521)). A split, or a link that retires nothing, stays within one.
  # A check that the successor's type may hold memberships would go here.
  def merge?(predecessor_ids, successor_ids, retire_predecessors)
    retire_predecessors && successor_ids.one? && predecessor_ids.none? { @units[it].retired }
  end

  def ensure_one_structure!(unit_ids)
    structures = unit_ids.map { structure_in_force(it) }.uniq
    return if structures.size == 1

    raise "A split, or a succession that retires nothing, can't cross structures: these units sit in #{structures.map { structure_label(it) }.to_sentence}"
  end

  # One check judges by one structure, so a change can't predate the unit joining it.
  def ensure_joined!(unit_id, structure_unit_id, on, until_on: nil)
    return if @structure_timelines.empty? || unit_id.nil? || unit_id == structure_unit_id

    all_days = structure_change_days(unit_id)
    days = all_days.select { until_on.nil? || it < until_on }
    checked = [ days.select { it <= on }.max, *days.select { it > on } ].compact
    return ensure_declared_by!(structure_unit_id, on) if checked.all? { beneath_on?(unit_id, structure_unit_id, it) }

    name = @units[unit_id].name
    joined = joined_on(unit_id, structure_unit_id, all_days)
    # Not known to be reachable: a unit checked against a structure sits in it today.
    raise "#{name} wasn't in #{structure_label(structure_unit_id)} on #{on}, so the change can't be dated then" unless joined

    raise "#{name} joined #{structure_label(structure_unit_id)} on #{joined}, so date the change then or later"
  end

  # A day before a structure's first rules is judged by today's structure above, which the declaring unit must have joined.
  # A day it stood withdrawn is refused by dated_rules instead.
  def ensure_ruled_from_above!(structure_unit_id, days, until_on: nil)
    first = first_declared_on(structure_unit_id)
    gaps = structure_unit_id ? days.select { first.nil? || it < first } : []
    return if gaps.empty?

    above = structure_in_force(structure_unit_id)
    ensure_joined!(structure_unit_id, above, gaps.min, until_on:)
    ensure_ruled_from_above!(above, gaps, until_on:)
  end

  def first_declared_on(structure_unit_id)
    structure_unit_id && @structure_timelines.fetch(structure_unit_id, []).first&.first
  end

  # Before its first declaration a structure has no rules to judge a change by.
  def ensure_declared_by!(structure_unit_id, on)
    first = first_declared_on(structure_unit_id)
    return unless first && on < first

    raise "#{structure_label(structure_unit_id).upcase_first} begins on #{first}, so date the change then or later"
  end

  # The start of the unit's latest stay in the structure; the declaring unit's own withdrawals don't end one.
  def joined_on(unit_id, structure_unit_id, days)
    days.reverse.take_while { beneath_on?(unit_id, structure_unit_id, it) }.last
  end

  # Only a move of the unit or an ancestor, or a declaration or withdrawal, changes its structure.
  def structure_change_days(unit_id)
    seen = Set.new
    queue = [ unit_id ]
    moves = []
    while (id = queue.shift)
      next unless seen.add?(id)

      history = @parents.fetch(id, {})
      moves.concat(history.keys)
      queue.concat(history.values.compact)
    end
    [ *moves, *@structure_timelines.values.flatten(1).map(&:first) ].uniq.sort
  end

  def beneath_on?(unit_id, structure_unit_id, day)
    seen = [ unit_id ]
    while (unit_id = parent_on(unit_id, day)) && !seen.include?(unit_id)
      return true if unit_id == structure_unit_id
      return false if declared_on?(unit_id, day)

      seen << unit_id
    end
    structure_unit_id.nil?
  end

  def declared_on?(unit_id, day)
    @structure_timelines.fetch(unit_id, []).select { it.first <= day }.last&.last.present?
  end

  def write_taxonomy(levels, effective_on:, defined_by_id:, rules: {})
    new_providers = new_level_providers(levels)
    levels = tidy_parents(with_stated_rules(normalise_levels(levels), rules))
    return if levels == tidy_parents(with_stated_rules(@levels))
    raise ArgumentError, "Level id is taken" if level_ids(levels).any? { kind_home(it).is_a?(String) }

    ensure_every_kind_can_sit!(levels)

    ensure_not_before_last_change!(effective_on)
    @levels.reject { |level| level_ids(levels).include?(level[:level_id]) }.each { ensure_no_longer_held!(it, effective_on) }

    in_use = live_units.map(&:level_id).uniq

    ensure_levels_in_use_keep_order!(levels, in_use)

    ensure_hris_levels_on_top!(level_ids(levels), new_providers)
    ensure_hris_kinds_fit!(levels, new_providers)
    ensure_units_still_fit!(new_providers, levels:, from: iso_date(effective_on))

    apply(OrgGraph::Events::TaxonomyDefined.new(data: {
      levels: levels,
      previous_levels: with_stated_rules(@levels),
      effective_on: iso_date(effective_on),
      defined_by_id: defined_by_id
    }))
    new_providers.each do |level_id, provider|
      apply(OrgGraph::Events::LevelProviderSet.new(data: {
        level_id: level_id,
        provider: provider,
        previous_provider: ESPALIA,
        effective_on: iso_date(effective_on),
        set_by_id: defined_by_id
      }))
    end
  end

  def live_unit!(unit_id, role: :unit)
    unit = @units[unit_id.to_s.downcase]
    label = role == :parent ? "Parent unit" : "Unit"
    raise UnitUnavailable.new("#{label} not found", role:) unless unit
    raise UnitUnavailable.new("#{label} is retired", role:, retired_name: unit.name) if unit.retired

    unit
  end

  def supplied_elsewhere_refusal(unit) = "#{HrisConfig.provider_label(unit.provider)} supplies #{unit.name}; change it there"

  def editable_unit!(unit_id, provider)
    unit = live_unit!(unit_id)
    unless require_provider(provider) == unit.provider
      raise supplied_elsewhere_refusal(unit)
    end

    unit
  end

  def level_provider(level_id)
    @level_providers.fetch(level_id, ESPALIA)
  end

  # Each type must have come from Espalia on every day from the change's
  # date, up to `before` when the unit holds it only until then. A refusal
  # names the earliest such day across every type.
  def ensure_espalia_since!(level_ids, on, before: nil)
    return unless on

    supplied = level_ids.filter_map { |level_id| supplied_otherwise(level_id, ESPALIA, from: on, before:)&.then { [ level_id, *it ] } }
    level_id, supplier, day = supplied.min_by(&:last)
    raise "#{any_kind_name(level_id)} came from #{HrisConfig.provider_label(supplier)} on #{day}, so no unit here can change to it" if day
  end

  # The first day from `from` that a type came from anyone but `provider`, by
  # its dated values: up to `before`, or through today when nil.
  #
  # @return [Array(String, String), nil] that provider and day
  def supplied_otherwise(level_id, provider, from:, before: nil)
    points = @kind_timelines.fetch(level_id, [])
    held = points.select { it.first <= from }.last&.then { [ from, it.last ] }
    later = points.select { it.first > from && (before.nil? || it.first < before) }
    [ held, *later ].compact.each do |day, kind|
      supplier = kind&.fetch(:provider, nil) || ESPALIA
      return [ supplier, day ] unless supplier == provider
    end
    nil
  end

  # A unit retiring with others may still hold sub-units among them; those
  # retire before it.
  def retirable_unit!(unit_id, provider, on:, retiring: [])
    unit = editable_unit!(unit_id, provider)
    raise "A unit can't retire before its last change on #{unit.changed_on}" if on < unit.changed_on
    others = retiring.map(&:unit_id) - [ unit.unit_id ]
    if live_units.any? { |child| child.parent_id == unit.unit_id && !others.include?(child.unit_id) }
      raise "Move or retire its sub-units first"
    end

    unit
  end

  # A succession's successors carry on from the unit, so bringing it back
  # would leave two units doing one job.
  def reinstatable_unit!(unit_id, retirement_id)
    unit = @units[require_id(unit_id, "Unit id")] or raise UnitUnavailable.new("Unit not found")
    raise "#{unit.name} isn't retired" unless unit.retired
    raise "This isn't #{unit.name}'s latest retirement" unless @retirements.dig(unit.unit_id, :event_id) == retirement_id
    raise "#{unit.name} was retired through a succession, so it can't come back" if @retirements.dig(unit.unit_id, :succession_id)
    raise supplied_elsewhere_refusal(unit) unless unit.provider == ESPALIA
    if (refusal = supplied_since_retirement_refusal(unit.unit_id))
      raise refusal
    end
    if returning_kind(unit) == unit.level_id && (!kind_home(unit.level_id) || kind_since_retirement(unit).any? { it.last.nil? })
      raise "#{unit.name}'s unit type has been removed, so #{unit.name} can't come back"
    end
    if (parent = unit.parent_id && @units[unit.parent_id])&.retired
      raise retired_parent_refusal(parent)
    end

    unit
  end

  # A retired parent comes back only the way it went.
  def retired_parent_refusal(parent)
    retirement = @retirements.fetch(parent.unit_id, {})
    provider = retirement[:provider] || ESPALIA
    if retirement[:succession_id]
      "#{parent.name} was retired through a succession, so it can't come back"
    elsif provider != ESPALIA
      "#{HrisConfig.provider_label(provider)} retired #{parent.name}, so it can't come back"
    else
      "#{parent.name} is retired too, so change its retirement back first"
    end
  end

  # The type's dated values from the one in force on the retirement date on.
  def kind_since_retirement(unit)
    points = @kind_timelines.fetch(unit.level_id, [])
    points.drop(points.rindex { it.first <= unit.retired_on } || 0)
  end

  def handed_over(unit, provider, external_ref, effective_on, handed_over_by_id, field:, previous_field:)
    if external_ref && live_units.any? { |other| other.provider == provider && other.external_ref == external_ref }
      raise "A live unit already mirrors #{provider} #{external_ref}"
    end

    OrgGraph::Events::UnitHandedOver.new(data: {
      unit_id: unit.unit_id, provider:, previous_provider: unit.provider, field:, previous_field:, external_ref:,
      previous_external_ref: unit.external_ref, effective_on: [ effective_on, unit.changed_on ].max, handed_over_by_id:
    })
  end

  # The HRIS is never refused, so a retirement it dates before the structure's
  # last change withdraws the structure on that change's day instead.
  def retire(unit, effective_on:, retired_by_id:, provider:, **succession)
    if @structures.key?(unit.unit_id)
      last = @structure_changed_on[unit.unit_id]
      withdrawn_on = effective_on
      if last && effective_on < last
        raise "#{unit.name}'s structure last changed on #{last}, so date its retirement then or later" if provider == ESPALIA

        withdrawn_on = last
      end
      withdrawn = withdrawal(unit, conversion: {}, effective_on: withdrawn_on, withdrawn_by_id: retired_by_id)
      apply(withdrawn)
    end
    apply(retirement(unit, effective_on:, retired_by_id:, withdrawal_id: withdrawn&.event_id, **succession))
  end

  def retirement(unit, effective_on:, retired_by_id:, withdrawal_id:, succession_id: nil, successor_ids: nil, changed_back_id: nil)
    OrgGraph::Events::UnitRetired.new(data: {
      unit_id: unit.unit_id,
      provider: unit.provider,
      effective_on: effective_on,
      retired_by_id: retired_by_id,
      succession_id: succession_id,
      successor_ids: successor_ids,
      withdrawal_id: withdrawal_id
    }.merge(changed_back_id ? { changed_back_id: } : {}))
  end

  # Every unit the given ones carry on from, however far back.
  def preceded_by(unit_ids)
    seen = Set.new
    pending = unit_ids.dup
    while (unit_id = pending.pop)
      @successions.each_value do |succession|
        next unless succession[:successor_ids].include?(unit_id)

        succession[:predecessor_ids].each { |id| pending << id if seen.add?(id) }
      end
    end
    seen
  end

  # A type can go once no unit holds it on the removal date or after. Days
  # before keep it, so history still reads it by its dated taxonomy.
  def ensure_no_longer_held!(level, effective_on)
    on = iso_date(effective_on)
    spans = @units.values.flat_map { |unit| held_spans(unit, level[:level_id]).map { [ unit, it ] } }
    holding = spans.select { |_, last_day| last_day.nil? }.map(&:first).uniq.sort_by(&:name)
    raise "#{level[:name]} can't be removed, as it holds #{holding.map(&:name).to_sentence}" if holding.any?

    unit, last_day = spans.max_by(&:last)
    return if unit.nil? || last_day < on

    raise "#{unit.name} was a #{level[:name]} until #{last_day}, so date its removal after then"
  end

  # The last day of each span a unit held a kind, nil for one it still holds.
  # A retired unit is still live on the day it retires.
  def held_spans(unit, level_id)
    return [] if unit.never_live

    points = @unit_kinds.fetch(unit.unit_id, {}).sort
    ends = points.drop(1).map { (Date.iso8601(it.first) - 1).iso8601 } + [ unit.retired_on ]
    points.zip(ends).select { |(_, kind), _| kind == level_id }.map(&:last)
  end

  def ensure_levels_in_use_keep_order!(levels, in_use)
    kept_order = level_ids(@levels) & in_use
    new_order = level_ids(levels) & in_use
    moved, passed = new_order.zip(kept_order).find { |new_id, old_id| new_id != old_id }
    return unless moved

    name = ->(id) { levels.find { |level| level[:level_id] == id }[:name] }
    raise "#{name[passed]} and #{name[moved]} both hold units, so #{name[passed]} must stay above #{name[moved]}"
  end

  # Levels an HRIS provides sit above every level Espalia holds, so the levels
  # top first run from HRIS ones to Espalia's and never back.
  def ensure_hris_levels_on_top!(ids, changes = {})
    providers = ids.map { |id| changes.fetch(id) { level_provider(id) } }
    first_espalia = providers.index(ESPALIA) || providers.size
    return if providers.drop(first_espalia).all?(ESPALIA)

    raise "Levels an HRIS provides must sit above every level Espalia holds"
  end

  # A level an HRIS provides may sit only beneath the one HRIS level its list
  # names (by default, the one directly above it), so handing a level over, or
  # inserting an HRIS level above one, can leave a unit where its kind may no
  # longer sit. A change dated in the past also covers the placements units
  # held since, retired units' included.
  def ensure_units_still_fit!(provider_changes, from:, levels: with_stated_rules(@levels))
    prospective = OrgGraph::Taxonomy.new(levels, providers: @level_providers.merge(provider_changes))
    stranded = misplaced_units(prospective) - misplaced_units
    if stranded.any?
      raise "These units wouldn't fit this structure, so move them first: #{stranded.map { describe_fit(it, prospective) }.join(', ')}"
    end

    held = placements_ended_after(from).select { fits?(it, taxonomy) && !fits?(it, prospective) }
    return if held.empty?

    raise "These units sat where this structure wouldn't allow after #{from}, so date it #{held.map(&:until_on).max} or later: " \
          "#{held.map { describe_held(it, prospective) }.join(', ')}"
  end

  # The placements that ended, by a move, a retirement or a change of type,
  # after a day. Each ends on the first day it no longer held: a move's or a
  # type change's date, or the day after a retirement, since a unit is still
  # live on the day it retires. A placement still held is today's, which
  # ensure_units_still_fit! checks on its own.
  def placements_ended_after(day)
    @units.values.reject(&:never_live).flat_map do |unit|
      points = @parents.fetch(unit.unit_id, {}).sort
      ends = points.drop(1).map(&:first) + [ unit.retired_on && (Date.iso8601(unit.retired_on) + 1).iso8601 ]
      points.zip(ends).flat_map do |(from, parent_id), until_on|
        next [] if until_on && (until_on <= day || until_on <= from)

        held_kinds(unit.unit_id, parent_id, from:, until_on:).filter_map do |start, finish|
          next unless finish && finish > day

          Placement.new(unit:, parent_id:, until_on: finish, level_id: kind_on(unit.unit_id, start),
                        parent_level_id: parent_id && kind_on(parent_id, start))
        end
      end
    end
  end

  # A placement split where the unit or its parent changed type, each span as
  # `[from, until_on]`, the last open-ended when the placement is.
  def held_kinds(unit_id, parent_id, from:, until_on:)
    starts = [ from, *kind_change_days(unit_id, parent_id).select { it > from && (until_on.nil? || it < until_on) } ].uniq.sort
    starts.zip(starts.drop(1) + [ until_on ])
  end

  def kind_change_days(*unit_ids)
    unit_ids.compact.flat_map { @unit_kinds.fetch(it, {}).keys }
  end

  def fits?(placement, rules)
    return rules.may_be_top?(placement.level_id) unless placement.parent_id

    rules.allows?(placement.level_id, beneath: placement.parent_level_id)
  end

  # A unit's latest change includes a sub-unit arriving beneath it or leaving,
  # so it can't be dated as retired while it still held one.
  def touch(unit_id, effective_on, by: nil)
    unit = @units[unit_id]
    return unless unit

    unit.changed_on = [ unit.changed_on, effective_on ].max
    touches = @touches[unit_id] ||= [ unit.created_on, [] ]
    if @applying
      wrote(unit_id)
      touches.last << [ @applying, effective_on ]
    elsif by
      touches.last << [ by, effective_on ]
    else
      touches[0] = [ touches.first, effective_on ].max
    end
  end

  # A move into or out of a structure dates its last change, so a withdrawn move's day leaves it with the move.
  def structure_changed(unit_id, effective_on)
    @structure_changed_on[unit_id] = [ @structure_changed_on[unit_id], effective_on ].compact.max
    changes = @structure_changes[unit_id] ||= [ nil, [] ]
    changes.last << [ @applying, effective_on ]
    wrote(unit_id) if @applying
  end

  def write_parent(unit_id, effective_on, parent_id)
    (@parent_writes[unit_id] ||= []) << [ @applying, effective_on, parent_id ]
    wrote(unit_id) if @applying
    (@parents[unit_id] ||= {})[effective_on] = parent_id
    @units[unit_id].parent_id = @parents[unit_id].max_by(&:first).last
  end

  def write_kind(unit_id, effective_on, level_id)
    (@kind_writes[unit_id] ||= []) << [ @applying, effective_on, level_id ]
    wrote(unit_id) if @applying
    (@unit_kinds[unit_id] ||= {})[effective_on] = level_id
    @units[unit_id].level_id = @unit_kinds[unit_id].max_by(&:first).last
  end

  # Each change keeps its date, the change it changes back, whether it stands withdrawn and its place in the log. The
  # changes traced to one change form its chain, indexed so a change back reworks only its own.
  def log_change(event)
    on, changed_back_id = event.data.values_at(:effective_on, :changed_back_id)
    @changes[@applying] = [ on, changed_back_id, false, @changes.size ]
    (@changed_back[changed_back_id] ||= []) << @applying if @changes.key?(changed_back_id)
  end

  def wrote(unit_id) = (@written[@applying] ||= Set.new) << unit_id

  # Each change keeps its writes, and each unit they touched reads from the rest.
  def withdraw_traced(id)
    on, changed_back_id = @changes[id]
    settle(chain_root(id)) if withdraws?(changed_back_id, on)
  end

  # Checks a change back that withdraws its changes against the structure as it reads with only those changes left of
  # their chains, so its own day is the last one and it still has a value to change back. A refused change back, or one
  # that writes nothing, leaves the marks as they were.
  def as_withdrawn(changed_back_ids, on)
    changed_back_ids = changed_back_ids.select { withdraws?(it, on) }
    return yield if changed_back_ids.empty?

    roots = changed_back_ids.map { chain_root(it) }.uniq
    begin
      roots.each { settle(it, pending: changed_back_ids.map { [ Object.new, on, it ] }, keep: changed_back_ids) }
      yield
    ensure
      roots.each { settle(it) }
    end
  end

  def settle(root, pending: [], keep: [])
    ids = chain(root).sort_by { @changes.dig(it, 3) }
    withdrawn = OrgGraph::Withdrawal.withdrawn(ids.map { [ it, *@changes[it].first(2) ] } + pending, keep:)
    mark_withdrawn(ids.select { withdrawn.include?(it) != @changes.dig(it, 2) })
  end

  def mark_withdrawn(flipped)
    return if flipped.empty?

    flipped.each { @changes[it][2] = !@changes.dig(it, 2) }
    units = flipped.flat_map { @written.fetch(it, []).to_a }.uniq
    units.each { rewrite_unit(it) if @units.key?(it) }
    units.each do |unit_id|
      steady, moves = @structure_changes[unit_id]
      next unless moves

      @structure_changed_on[unit_id] = [ steady, *moves.reject { @changes.dig(it.first, 2) }.map(&:last) ].compact.max
    end
  end

  def chain_root(id)
    id = @changes.dig(id, 1) while @changes.key?(@changes.dig(id, 1))
    id
  end

  def chain(id) = [ id, *@changed_back.fetch(id, []).flat_map { chain(it) } ]

  def withdraws?(changed_back_id, on)
    original = changed_back_id && @changes[changed_back_id]
    original && OrgGraph::Withdrawal.withdraws?(on, original.first)
  end

  def rewrite_unit(unit_id)
    unit = @units[unit_id]
    standing = ->(log) { log.fetch(unit_id, []).reject { @changes.dig(it.first, 2) } }
    @parents[unit_id] = standing.(@parent_writes).to_h { |_, on, parent_id| [ on, parent_id ] }
    @unit_kinds[unit_id] = standing.(@kind_writes).to_h { |_, on, level_id| [ on, level_id ] }
    unit.parent_id = @parents[unit_id].max_by(&:first)&.last
    unit.level_id = @unit_kinds[unit_id].max_by(&:first)&.last || unit.level_id
    unit.changed_on = standing_changed_on(unit)
  end

  def standing_changed_on(unit)
    steady, traced = @touches.fetch(unit.unit_id, [ unit.created_on, [] ])
    unmade = @unmade.values.flatten.to_set
    [ steady, *traced.reject { @changes.dig(it.first, 2) || @reinstated.include?(it.first) || unmade.include?(it.first) }.map(&:last) ].max
  end

  def dated_after_creation(unit, effective_on)
    effective_on = iso_date(effective_on)
    raise "The unit was created on #{unit.created_on}" if effective_on < unit.created_on

    effective_on
  end

  def ensure_kind_fits!(unit, level_id)
    structure_unit_id = structure_in_force(unit.unit_id)
    rules = kinds_at(structure_unit_id)
    raise "#{any_kind_name(level_id)} isn't a unit type of #{structure_label(structure_unit_id)}" unless rules.kind(level_id)

    kind = rules.kind(level_id).name
    parent = unit.parent_id && @units[unit.parent_id]
    parent_kind = seated_parent_kind(unit.parent_id)
    misfits = []
    if parent_kind.nil?
      misfits << "#{unit.name} at the top" unless rules.may_be_top?(level_id)
    elsif !rules.allows?(level_id, beneath: parent_kind)
      misfits << "#{unit.name} under #{parent.name} (#{rules.kind(parent_kind).name})"
    end
    # A declaring unit's sub-units sit at the top of its own structure.
    stranded = @structures.key?(unit.unit_id) ? [] : live_units.select { it.parent_id == unit.unit_id && !rules.allows?(it.level_id, beneath: level_id) }
    misfits += stranded.sort_by(&:name).map { "#{it.name} (#{rules.kind(it.level_id).name}) under #{unit.name}" }
    return if misfits.empty?

    raise "#{unit.name} can't change to #{kind}, as these wouldn't fit: #{misfits.join(', ')}"
  end

  # A change must fit each day from its date, by that day's rules: the parent
  # the unit had then, and the sub-units beneath it then. Days after today
  # count too, since a move can be dated ahead.
  def ensure_kind_fitted_since!(unit, level_id, from:)
    structure_unit_id = structure_in_force(unit.unit_id)
    ensure_joined!(unit.unit_id, structure_unit_id, from)
    days = [ from, *kind_fit_days(unit.unit_id).select { it > from } ].uniq.sort
    ensure_ruled_from_above!(structure_unit_id, days)

    days.each do |day|
      rules = dated_rules(structure_unit_id, day)
      raise "#{any_kind_name(level_id)} didn't exist on #{day}, so date the change later" unless rules.kind(level_id)

      misfits = kind_misfits_on(unit, level_id, day, rules, structure_unit_id:)
      next if misfits.empty?

      kind = rules.kind(level_id).name
      raise "On #{day}, #{kind} wouldn't fit: #{misfits.join(', ')}" if day > today
      raise "On #{day}, #{kind} wouldn't have fit: #{misfits.join(', ')}. Date the change later"
    end
  end

  # The days the fit can change: the rules', and those on which the unit,
  # any parent it had, or any unit ever beneath it moved, changed type or
  # retired.
  def kind_fit_days(unit_id)
    children = @parents.select { |_, points| points.value?(unit_id) }.keys
    related = [ unit_id, *@parents.fetch(unit_id, {}).values.compact, *children ].uniq
    [ *rule_days,
      *related.flat_map { [ *@parents.fetch(it, {}).keys, *@unit_kinds.fetch(it, {}).keys ] },
      *children.filter_map { (retired_on = @units[it]&.retired_on) && (Date.iso8601(retired_on) + 1).iso8601 } ]
  end

  def kind_misfits_on(unit, level_id, day, rules, structure_unit_id: nil)
    parent_id = parent_on(unit.unit_id, day)
    parent_id = nil if parent_id == structure_unit_id && declared_on?(parent_id, day)
    parent_kind = parent_id && kind_on(parent_id, day)
    kind = rules.kind(level_id).name
    misfits = []
    if parent_id.nil?
      misfits << "#{unit.name} (#{kind} at the top)" unless rules.may_be_top?(level_id)
    elsif rules.kind(parent_kind) && !rules.allows?(level_id, beneath: parent_kind)
      misfits << "#{unit.name} (#{kind} under #{rules.kind(parent_kind).name})"
    end
    children = @units.values.select { live_on?(it, day) && parent_on(it.unit_id, day) == unit.unit_id }
    children.sort_by(&:name).each do |child|
      child_kind = kind_on(child.unit_id, day)
      next if !rules.kind(child_kind) || rules.allows?(child_kind, beneath: level_id)

      misfits << "#{child.name} (#{rules.kind(child_kind).name} under #{kind})"
    end
    misfits
  end

  def kind_on(unit_id, day)
    @unit_kinds.fetch(unit_id, {}).select { |from, _| from <= day }.max_by(&:first)&.last || @units[unit_id]&.level_id
  end

  def live_on?(unit, day) = !unit.never_live && unit.created_on <= day && (unit.retired_on.nil? || unit.retired_on >= day)

  # A parent must be live and of a kind the unit's kind may sit beneath, and a
  # mirrored unit never hangs beneath one Espalia holds. A back-dated placement
  # must also fit the kinds' rules on each day it holds, as the history shows
  # them; one that a later move ends before today answers only to those days.
  def ensure_placeable!(provider, level_id, parent_id, on:, until_on: nil, unit_id: nil, returning_as: nil)
    held_today = until_on.nil? || until_on > today
    parent = parent_id && @units[parent_id]
    if parent_id
      raise "Parent unit not found" unless parent
      raise "Parent unit is retired" if parent.retired
      raise "The parent unit was created on #{parent.created_on}" if on < parent.created_on
    end
    structure_unit_id = structure_beneath_while_held(parent_id, until_on)
    rules = kinds_at(structure_unit_id)
    raise "#{any_kind_name(level_id)} isn't a unit type of #{structure_label(structure_unit_id)}" unless rules.kind(level_id)

    parent_kind = parent_id && parent_id != structure_unit_id ? @units[parent_id]&.level_id : nil
    if parent_kind.nil?
      where = structure_unit_id ? "at the top of #{structure_label(structure_unit_id)}" : "at the top"
      raise "#{rules.kind(level_id).name} can't sit #{where}" if held_today && !rules.may_be_top?(level_id)
    elsif held_today && !rules.allows?(level_id, beneath: parent_kind)
      raise "#{rules.kind(level_id).name} can't sit under #{rules.kind(parent_kind).name}"
    end
    raise "A mirrored unit can't sit beneath a unit Espalia holds" if parent && provider != ESPALIA && parent.provider == ESPALIA
    ensure_not_withdrawn_since!(parent_id, on, until_on:)
    ensure_joined!(unit_id, structure_unit_id, on, until_on:)
    ensure_joined!(parent_id, structure_unit_id, on, until_on:)
    ensure_begun_by!(level_id, parent_id, unit_id:, on:, until_on:, structure_unit_id:)

    ensure_placeable_while_held!(level_id, parent_id, unit_id:, on:, until_on:, structure_unit_id:, returning_as:)
  end

  # Ahead of the days judged from above, whose refusal can name a day later than
  # need be. The structure's first day may be refused too, if it was withdrawn
  # since, so the rules as of that day name the earliest one that passes.
  def ensure_begun_by!(level_id, parent_id, unit_id:, on:, until_on:, structure_unit_id:)
    first = first_declared_on(structure_unit_id)
    return unless first && on < first

    ensure_placeable_while_held!(level_id, parent_id, unit_id:, on: first, until_on:, structure_unit_id:)
    ensure_declared_by!(structure_unit_id, on)
  end

  # A withdrawal retyped the units beneath to the rules above it, so a change
  # can't hold beneath the structure on a day it still stood declared. A
  # parent that left first was retyped by its own move, which ensure_joined!
  # dates. A kind change can't reach this: the withdrawal retyped the unit.
  def ensure_not_withdrawn_since!(parent_id, on, until_on: nil)
    return if parent_id.nil? || @structure_timelines.each_value.all? { it.last.last }

    days = [ on, *structure_change_days(parent_id).select { it > on } ]
           .select { it <= today && (until_on.nil? || it < until_on) }
    withdrawn = @structure_timelines.filter_map do |structure_unit_id, points|
      withdrawn_on = points.last.first
      next if points.last.last
      next unless parent_id == structure_unit_id || (!declared_on?(parent_id, withdrawn_on) && beneath_on?(parent_id, structure_unit_id, withdrawn_on))
      next unless days.any? { governs_children_on?(structure_unit_id, parent_id, it) }

      [ withdrawn_on, structure_unit_id ]
    end
    return if withdrawn.empty?

    withdrawn_on, structure_unit_id = withdrawn.max
    raise "#{structure_label(structure_unit_id).upcase_first} was withdrawn on #{withdrawn_on}, so date the change then or later"
  end

  # A parent declaring its own structure governs its children itself, so the
  # structure above it doesn't on that day.
  def governs_children_on?(structure_unit_id, parent_id, day)
    return false unless declared_on?(structure_unit_id, day)
    return true if parent_id == structure_unit_id

    !declared_on?(parent_id, day) && beneath_on?(parent_id, structure_unit_id, day)
  end

  # Each day reads the kinds the unit and its parent held then, so a back-dated
  # move answers to a type either has since changed. A unit `returning_as` a
  # type given a new id takes it from the day it returns, or from the day
  # that id began if the unit returns earlier.
  def ensure_placeable_while_held!(level_id, parent_id, unit_id:, on:, until_on:, structure_unit_id: nil, returning_as: nil)
    later = [ *rule_days, *kind_change_days(unit_id, parent_id) ]
            .select { it > on && (until_on.nil? || it < until_on) }
    days = [ on, *later ].uniq.sort
    ensure_ruled_from_above!(structure_unit_id, days, until_on:)
    days.each do |day|
      level_id = returned_as_on(structure_unit_id, returning_as, day) || kind_on(unit_id, day) if unit_id
      seated = parent_id && !(parent_id == structure_unit_id && declared_on?(parent_id, day))
      parent_level_id = seated ? kind_on(parent_id, day) : nil
      rules = dated_rules(structure_unit_id, day)
      unless rules.kind(level_id)
        next unless structure_unit_id

        raise "#{any_kind_name(level_id)} wasn't a unit type in #{structure_label(structure_unit_id)} on #{day}, so date the change later"
      end
      next unless parent_level_id.nil? || rules.kind(parent_level_id)
      next if parent_level_id ? rules.allows?(level_id, beneath: parent_level_id) : rules.may_be_top?(level_id)

      where = parent_level_id ? "under #{rules.kind(parent_level_id).name}" : "at the top"
      raise "On #{day}, #{rules.kind(level_id).name} couldn't sit #{where}, so the change can't be dated before its rules allowed it"
    end
  end

  # A structure's rules on a day. Before a declared structure's first rules
  # its units answer to the structure above. A day it stood withdrawn has no
  # rules to judge by, so a change can't hold across one; the day it names
  # is no earlier than the first rules of a structure nested beneath.
  def dated_rules(structure_unit_id, day, begins: nil)
    return rules_on(day) unless structure_unit_id

    timeline = @structure_timelines.fetch(structure_unit_id, [])
    point = timeline.select { it.first <= day }.last
    return dated_rules(structure_in_force(structure_unit_id), day, begins: [ begins, timeline.first&.first ].compact.max) unless point

    point.last or raise UnreadableHistory, "#{structure_label(structure_unit_id).upcase_first} stood withdrawn on #{day}, " \
                        "so date the change #{[ declared_again_after(structure_unit_id, day), begins ].compact.max} or later"
  end

  def declared_again_after(structure_unit_id, day)
    @structure_timelines.fetch(structure_unit_id).find { it.first > day && it.last }&.first
  end

  def rule_days = [ *@kind_timelines.values.flatten(1), *@structure_timelines.values.flatten(1) ].map(&:first)

  # The kinds of unit as they stood on a day, each with the rules it had then.
  def rules_on(day)
    kinds = @kind_timelines.filter_map { |level_id, points| points.select { it.first <= day }.last&.last&.merge(level_id:) }
                           .sort_by { it[:position] }
    OrgGraph::Taxonomy.new(kinds.map { it.except(:position, :provider) }, providers: kinds.to_h { [ it[:level_id], it[:provider] ] })
  end

  # Keeps each kind's dated values as the history does: a change takes effect
  # on its date, or on the kind's last change if that is later.
  def revise_kind(level_id, effective_on)
    points = (@kind_timelines[level_id] ||= [])
    latest = points.last&.last
    value = yield(latest)
    return if value == latest

    from = [ effective_on.to_s.presence || "0000-01-01", points.last&.first ].compact.max
    points.reject! { it.first == from }
    points << [ from, value ]
  end

  def live_units
    @units.values.reject(&:retired)
  end

  # The ids above a unit, its parent first. Stops at a loop, so it always ends.
  def ancestor_ids(unit_id)
    ids = []
    while (unit_id = @units[unit_id]&.parent_id) && !ids.include?(unit_id)
      ids << unit_id
    end
    ids
  end

  # Whether placing a unit beneath a parent from a date makes it its own
  # ancestor, today or on any day the move covers. A back-dated move can loop
  # on a day between other moves when today's placement shows no loop.
  def loops?(unit_id, parent_id, from:)
    return true if [ parent_id, *ancestor_ids(parent_id) ].include?(unit_id)

    until_on = @parents[unit_id].keys.select { |on| on > from }.min
    days = @parents.values.flat_map(&:keys).select { |on| on > from && (until_on.nil? || on < until_on) }
    [ from, *days ].uniq.any? { |on| ancestor_ids_on(parent_id, on).include?(unit_id) }
  end

  # The ids above a unit on a day, its parent first, by each unit's dated moves.
  def ancestor_ids_on(unit_id, on)
    ids = [ unit_id ]
    while (parent_id = parent_on(ids.last, on)) && !ids.include?(parent_id)
      ids << parent_id
    end
    ids.drop(1)
  end

  def parent_on(unit_id, on)
    @parents.fetch(unit_id, {}).select { |from, _| from <= on }.max_by(&:first)&.last
  end

  def level_index(level_id)
    level_ids(@levels).index(level_id)
  end

  def level_ids(levels)
    levels.map { |level| level[:level_id] }
  end

  # The providers named for levels the taxonomy doesn't hold yet, Espalia's left out.
  def new_level_providers(levels)
    Array(levels).each_with_object({}) do |level, providers|
      level = level.to_h.symbolize_keys
      next if level[:provider].nil?

      level_id = require_id(level[:level_id], "Level id")
      provider = require_provider(level[:provider])
      if level_index(level_id)
        raise "Change an existing level's provider with set_level_provider" unless provider == level_provider(level_id)
      elsif provider != ESPALIA
        providers[level_id] = provider
      end
    end
  end

  # A level keeps the rules it stated when the taxonomy is redefined around it.
  def with_stated_rules(levels, rules = {})
    stated = @level_rules.merge(rules)
    levels.map { |level| level.slice(:level_id, :name).merge(stated.fetch(level[:level_id], {})) }
  end

  # Lists each kind's parents in taxonomy order, without the kinds that went.
  def tidy_parents(levels)
    ids = level_ids(levels)
    levels.map { |level| level.key?(:parent_level_ids) ? level.merge(parent_level_ids: ids & level[:parent_level_ids]) : level }
  end

  # A kind's first unit sits at the top or under a unit of a kind that can
  # already have one, so two kinds that list only each other can never start.
  def ensure_every_kind_can_sit!(levels)
    stuck = unseated(levels)
    raise "#{stuck[:name]} would have nowhere to sit, so give it another place first" if stuck
  end

  # @return [Hash, nil] a level that can't be reached from a top type, if any
  def unseated(levels)
    seated = levels.reject { |level| level[:top] == false }.map { |level| level[:level_id] }
    loop do
      more = levels.select { |level| !seated.include?(level[:level_id]) && Array(level[:parent_level_ids]).intersect?(seated) }
      break if more.empty?

      seated += more.map { |level| level[:level_id] }
    end
    levels.find { |level| !seated.include?(level[:level_id]) }
  end

  # The mirror reads one field per kind, top first, so a kind an HRIS provides
  # can take its parent only from one kind above it that an HRIS provides too.
  def ensure_hris_kinds_fit!(levels, changes = {})
    providers = @level_providers.merge(changes)
    hris = ->(id) { providers.fetch(id, ESPALIA) != ESPALIA }
    ids = level_ids(levels)
    levels.each_with_index do |level, index|
      next unless level.key?(:parent_level_ids) && hris.(level[:level_id])

      parents = level[:parent_level_ids]
      next if level[:top] != false && parents.size <= 1 && (parents - ids.first(index).select(&hris)).empty?

      raise "#{level[:name]} can sit only at the top, or under one type above it that an HRIS provides, " \
            "while it comes from #{HrisConfig.provider_label(providers[level[:level_id]])}"
    end
  end

  def ensure_no_hris_kind_lists!(level_id)
    lister = with_stated_rules(@levels).find do |level|
      level[:level_id] != level_id && level_provider(level[:level_id]) != ESPALIA && Array(level[:parent_level_ids]).include?(level_id)
    end
    return unless lister

    raise "#{level_name(level_id)} can't come back to Espalia while #{lister[:name]}, " \
          "which comes from #{HrisConfig.provider_label(level_provider(lister[:level_id]))}, can sit under it"
  end

  # A kind's rules as an event states them: its parent kinds, in taxonomy
  # order, and whether it may sit at the top.
  # A unit of a kind that lists only itself needs a parent of its own kind
  # first, so it could sit nowhere unless it may also sit at the top.
  def kind_rules(kind_id, parent_ids, top)
    ids = level_ids(@levels) | [ kind_id ]
    parent_ids = Array(parent_ids).map { |id| require_id(id, "Parent level id") }.uniq
    unknown = parent_ids - ids
    raise ArgumentError, "Not in the taxonomy: #{unknown.join(', ')}" if unknown.any?
    raise ArgumentError, "Top must be true or false" unless [ true, false ].include?(top)
    raise ArgumentError, "A unit type needs somewhere to sit: under another type, or at the top" if !top && (parent_ids - [ kind_id ]).empty?

    { parent_level_ids: parent_ids.sort_by { |id| ids.index(id) }, top: }
  end

  def describe_fit(unit, rules)
    parent = unit.parent_id && @units[unit.parent_id]
    kind = rules.kind(unit.level_id).name
    "#{unit.name} (#{parent ? "#{kind} under #{rules.kind(parent.level_id).name}" : "#{kind} at the top"})"
  end

  def describe_held(placement, rules)
    kind = rules.kind(placement.level_id).name
    where = placement.parent_id ? "under #{rules.kind(placement.parent_level_id).name}" : "at the top"
    "#{placement.unit.name} (#{kind} #{where} until #{placement.until_on})"
  end

  def level_name(level_id) = @levels.find { |level| level[:level_id] == level_id }&.dig(:name)

  def any_kind_name(level_id)
    level_name(level_id) || @structures.values.filter_map { it.kind(level_id)&.name }.first || "That unit type"
  end

  # The kinds' history dates each change no earlier than the last, so a
  # change dated before it would be recorded on a day it wasn't made.
  # A structure that takes effect later belongs in a plan, so a change is
  # dated today or earlier. A future-dated change an older stream holds is
  # left out of the comparison, so it can't lock out today's changes.
  def ensure_not_before_last_change!(effective_on)
    on = iso_date(effective_on)
    raise "A change to the unit types can't be dated after today. Date it today or earlier; plan a future structure in a plan" if on > today

    last = @kinds_change_dates.select { it <= today }.max
    return unless last && on < last

    raise "The unit types last changed on #{last}, so a change can't be dated before it"
  end

  def today = Tenant.today.iso8601

  def normalise_levels(levels)
    levels = Array(levels).map do |level|
      level = level.to_h.symbolize_keys
      { level_id: require_id(level[:level_id], "Level id"), name: level[:name].to_s.strip }
    end
    raise ArgumentError, "A structure needs at least one unit type" if levels.empty?
    raise ArgumentError, "Every unit type needs a name" if levels.any? { |level| level[:name].empty? }
    raise ArgumentError, "Unit type ids must be unique" unless level_ids(levels).uniq.size == levels.size
    raise ArgumentError, "Unit type names must be unique" unless levels.map { |level| level[:name].downcase }.uniq.size == levels.size

    levels
  end

  def require_id(id, label)
    raise ArgumentError, "#{label} must be a UUID" unless UUID.match?(id.to_s)

    id.to_s.downcase
  end

  def require_ids(ids, label)
    ids = Array(ids).map { |id| require_id(id, "A #{label} id") }.uniq
    raise ArgumentError, "A succession needs at least one #{label}" if ids.empty?

    ids
  end

  def require_name(name)
    name = name.to_s.strip
    raise ArgumentError, "Name can't be blank" if name.empty?

    name
  end

  def require_provider(provider)
    provider = provider.to_s
    raise ArgumentError, "Unknown provider: #{provider}" unless PROVIDERS.include?(provider)

    provider
  end

  def require_level_field(provider, field)
    field = field.to_s.strip.presence
    raise ArgumentError, "A field needs an HRIS provider, not #{ESPALIA}" if field && provider == ESPALIA

    field
  end

  # @return [Hash{String => String}]
  def require_fields(fact, provider, fields)
    fields = (fields || {}).to_h { |part, path| [ part.to_s, path.to_s.strip ] }
    return fields if fields.empty?

    raise ArgumentError, "A field needs an HRIS provider, not #{ESPALIA}" if provider == ESPALIA

    unknown = fields.keys - MAPPABLE_FIELDS.fetch(fact, [])
    raise ArgumentError, "No field can be chosen for #{fact} #{unknown.join(', ')}" if unknown.any?
    raise ArgumentError, "A field needs a path" if fields.value?("")

    fields
  end

  def iso_date(value)
    raise ArgumentError, "Effective date is required" if value.blank?

    (value.is_a?(String) ? Date.iso8601(value) : value.to_date).iso8601
  rescue Date::Error, NoMethodError
    raise ArgumentError, "Invalid effective date: #{value.inspect}"
  end
end
