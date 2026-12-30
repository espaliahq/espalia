# frozen_string_literal: true

# "Change it back": undoes one entry of a unit's activity, or every entry of
# one cause, by issuing the inverses as new events. History keeps both;
# nothing is deleted.
#
# The inverse goes through the ordinary handlers, under the same actor, so it
# is refused wherever the change itself would be. It is also refused for an
# entry another provider supplied, for one already changed back, and for one
# a later change to the same fact has overtaken, in any unit it touched.
#
# The inverse takes effect when the original did, unless the caller names
# another date, so the fact reads as if the change never happened.
#
class OrgGraph::ChangeBackHandler
  include OrgGraph::Authorization

  TRACED_DETAILS = %w[UnitRenamed UnitOwnerAdded UnitOwnerRemoved].freeze
  private_constant :TRACED_DETAILS
  ESPALIA = OrgGraph::StructureAggregate::ESPALIA
  WHOLE_STRUCTURE = "This came with a change to a unit's own structure, so change the whole change back"
  WHOLE_MOVE = "This came with a move between structures, so change the whole change back"
  WHOLE_RETIREMENT = "This came with a unit's retirement, so change the whole change back"
  WHOLE_CREATION = "This created the unit along with other changes, so change the whole change back"
  GRANT = "A tenant admin changes who may edit the Org Graph in Org Graph settings, not here"
  STATUS = "Mark them as left or returned again instead"
  NOT_NOW = "This can't be changed back right now"
  REPLACED = " replaced this since, so it can't be changed back"
  LEFT_OUT_WITH_END = %w[MembershipSet MembershipMoved UnitOwnerRemoved].freeze
  ALREADY = "This change has already been changed back"
  WITHDREW_RESTORED = "This change withdrew a change to a unit that was restored on a later day, so it can't be " \
                      "changed back; make the change again instead"
  RESHAPES = %w[UnitMoved UnitKindChanged].freeze
  LATER_SHAPES = %w[UnitMoved UnitKindChanged UnitRetired UnitCreated TaxonomyDefined].freeze
  # A trial's reasons that name a rule or a date, not the change that stands in the way.
  DATED = /, so date (this|the change)\b.*\z/
  # A reason a later shape near the unit may explain; other dated reasons are blamed only on a later structure.
  UNACTIONABLE = [ /, so date this then or later\z/, /\A.+ can't sit under .+\z/ ].freeze
  # The rows a change back reads to choose what to invert.
  ACTIVITY = OrgGraph::Projections::UnitActivity::PROJECTION_NAME
  # Matched by exact class, so a bug that subclasses one still raises.
  UNREADABLE = [ RubyEventStore::EventNotFound, KeyError ].freeze

  # @param actor [AuthorizationContext, Object] as for {OrgGraph::CommandHandler}
  # @param repository [OrgGraph::Repository]
  def initialize(actor:, repository: OrgGraph::Repository.new)
    @actor = actor!(actor)
    @repository = repository
    @left_out_ids = []
  end

  # @return [Array<String>] the people the last change back left out of a unit
  #   it brought back, as they weren't here on every day since
  attr_reader :left_out_ids

  # @param entry [OrgUnitActivity] the entry to change back
  # @param effective_on [Date, String, nil] when the inverse takes effect;
  #   the original's effective date when nil
  # @raise [RuntimeError] if the entry can't be changed back
  # @raise [OrgGraph::Authorization::Refused] if the actor can't make the inverse change
  def change_back(entry, effective_on: nil)
    reverse(effective_on:) { OrgUnitActivity.where(event_id: entry.event_id).order(position: :desc) }
  end

  # Changes back every entry written under one cause, such as one approved
  # plan change, newest first, under one new cause. Refused as a whole unless
  # every part can be changed back; a later change from inside the same cause
  # doesn't count against an earlier part, as it is reversed first. The inverses
  # share the request's cause, or a new one outside a request.
  #
  # @param cause_id [String] as {OrgUnitActivity::Group#cause_id}
  # @param effective_on [Date, String, nil] as for {#change_back}
  # @return [Integer] how many ends a retirement held back stayed where they were
  # @raise [RuntimeError] if any part can't be changed back
  # @raise [OrgGraph::Authorization::Refused] if the actor can't make every inverse change
  def change_back_group(cause_id, effective_on: nil)
    inverse_cause = AuditMetadata.current[:correlation_id] || SecureRandom.uuid_v7
    reverse(effective_on:, apart_from: cause_id, inverse_cause:) { OrgUnitActivity.caused_by(cause_id) }
  end

  # Why {#change_back} would refuse the entry, read without taking a lock or
  # writing, so a screen offers the button only where it would work. A refusal
  # that depends on the write itself still surfaces only from {#change_back};
  # a retirement's request checks for one here too. What it reads of the entry's whole cause is kept for
  # the handler's life, which is one page.
  #
  # @param entry [OrgUnitActivity]
  # @return [String, nil] the reason, or nil when it can be changed back
  def refusal(entry)
    previewing { reading_causes { refusal_for(OrgUnitActivity.where(event_id: entry.event_id)) } }
  end

  # As {#refusal}, for {#change_back_group}.
  #
  # @param cause_id [String]
  # @return [String, nil]
  def group_refusal(cause_id)
    previewing { reading_causes { cause_refusal(cause_id) } }
  end

  # How many ends a retirement held back would stay where they are if
  # {#change_back_group} ran now, read as the write would lift them. A fault
  # reads as none, as the button it sits under is refused then too.
  #
  # @param cause_id [String]
  # @return [Integer]
  def ends_kept(cause_id)
    previewing do
      ProjectionVersion.unless_rebuilding(ACTIVITY) do
        OrgUnitActivity.caused_by(cause_id).where(event_type: "UnitRetired").to_a.sum { kept_caps(it).size }
      end
    end
  rescue ProjectionVersion::Rebuilding
    0
  rescue *UNREADABLE => e
    Rails.error.report(e, handled: true)
    0
  end

  # The people a retirement's change back would leave out if
  # {#change_back_group} ran now: those it took out who weren't employed on
  # every day since. Their memberships stay ended. Read as the write reads
  # them, and once per page, as {#forget_reads} says. A fault reads as none,
  # as the button it sits under is refused then too.
  #
  # @param cause_id [String]
  # @return [Array<String>] person ids
  def left_out(cause_id)
    previewing do
      ProjectionVersion.unless_rebuilding(ACTIVITY) do
        entries = OrgUnitActivity.caused_by(cause_id).to_a
        left_out_ends(entries, retirements(entries)).map(&:person_id).uniq
      end
    end
  rescue ProjectionVersion::Rebuilding
    []
  rescue *UNREADABLE => e
    Rails.error.report(e, handled: true)
    []
  end

  # Whether {#change_back_group} would bring the unit back with none of the
  # members its retirement took out, as the write decides it. A fault reads
  # as no, as the button it sits under is refused then too.
  #
  # @param cause_id [String]
  # @param unit_id [String]
  # @return [Boolean]
  def comes_back_empty?(cause_id, unit_id)
    previewing do
      ProjectionVersion.unless_rebuilding(ACTIVITY) do
        entries = OrgUnitActivity.caused_by(cause_id).to_a
        retirement = retirements(entries, unit_id).first
        retirement.present? && returns_none?(retirement, entries, left_out_ends(entries, [ retirement ]).map(&:person_id).uniq)
      end
    end
  rescue ProjectionVersion::Rebuilding
    false
  rescue *UNREADABLE => e
    Rails.error.report(e, handled: true)
    false
  end

  private

  # A page fails closed: a fault in a check refuses the button, where a write raises it.
  def previewing
    outer, @previewing = @previewing, true
    yield
  ensure
    @previewing = outer
  end

  # Every part of a retirement asks about its whole cause, so a page answers each once; a write decides under its locks.
  def reading_causes
    outer, @reading_causes = @reading_causes, true
    yield
  ensure
    @reading_causes = outer
  end

  def cause_refusal(cause_id)
    fresh = -> { previewing { refusal_for(OrgUnitActivity.caused_by(cause_id), apart_from: cause_id) } }
    return fresh.call unless @reading_causes

    (@cause_refusals ||= {}).fetch(cause_id) { @cause_refusals[cause_id] = fresh.call }
  end

  # Takes a relation and reads it under the guard, so no check judges rows read mid-rebuild.
  def refusal_for(rows, apart_from: nil)
    ProjectionVersion.unless_rebuilding(ACTIVITY) do
      entries = still_due(rows.to_a, apart_from:)
      ensure_reversible!(entries, apart_from:)
      reading { inverted(entries).each { authorize_inverse!(it) } }
    end
    nil
  rescue Refused, RuntimeError, ProjectionVersion::Rebuilding => e
    e.message
  rescue *UNREADABLE => e
    raise unless @previewing && UNREADABLE.include?(e.class)

    Rails.error.report(e, handled: true)
    NOT_NOW
  end

  # The check the handler behind each undo_* makes.
  def authorize_inverse!(entry)
    case entry.event_type
    when "MembershipSet", "MembershipEnded" then authorize_membership!(entry.person_id, entry.unit_id)
    when "MembershipMoved"
      from, to = entry.after ? [ entry.unit_id, entry.other_unit_id ] : [ entry.other_unit_id, entry.unit_id ]
      authorize_move_membership!(entry.person_id, from, to)
    when "UnitMoved"
      authorize_move_unit!(entry.unit_id, entry.before["parent_id"])
      authorize_move_back_across!(entry) if across?(entry)
    when "UnitKindChanged"
      authorize_unit_kind!(entry.unit_id, loaded_structure.structure_left_by(entry.unit_id)) unless created_kind?(entry)
    when "UnitCreated"
      authorize_unit!(entry.unit_id)
      authorize_create_across!(*creation_held(entry)) if held_creation?(entry)
    when "TaxonomyDefined" then authorize_structure_of!(entry.unit_id)
    when "UnitRetired"
      caps_of([ entry ]).map(&:person_id).uniq.each { authorize_membership!(it, entry.unit_id) }
      authorize_new_unit!((unit_for(entry.unit_id) or raise "Unit not found").parent_id)
      authorize_structure_of!(entry.unit_id) if withdrawal_of(entry)
    else authorize_unit!(entry.unit_id)
    end
  end

  # Mid-rebuild the activity rows are only those replayed so far, so the read
  # and the inverses it chooses hold the rebuild off until they commit.
  def reverse(effective_on:, apart_from: nil, inverse_cause: nil, &rows)
    ActiveRecord::Base.transaction do
      ProjectionVersion.unless_rebuilding(ACTIVITY) do
        held = lock(rows.call)
        forget_reads
        entries = still_due(rows.call.to_a, apart_from:)
        raise "This change is still being written; try again in a moment" unless streams(entries) | capped_people(entries) <= held
        ensure_reversible!(entries, apart_from:, named_day: effective_on)
        ensure_on_or_after_brought_back!(entries, effective_on) if effective_on
        ensure_on_or_after_restorations!(entries, effective_on) if apart_from && effective_on
        build_handlers(cause_id: inverse_cause)
        earlier = OrgUnitActivity.where(changes_back_id: entries.map(&:event_id)).distinct.pluck(:event_id)
        left_out = left_out_parts(entries, entries.select { it.event_type == "UnitRetired" })
        @left_out_ids = left_out.map(&:person_id).uniq
        ends_kept = @repository.one_moment { as_refusal { write_inverses(entries, effective_on:, apart_from:) } }
        entries.uniq(&:event_id).reject { cap?(it, entries) || left_out.include?(it) }.each { ensure_inverted!(it, earlier:) }
        ends_kept
      end
    end
  end

  # Sends each inverse through the handlers {#build_handlers} made, or a trial's.
  def write_inverses(entries, effective_on:, apart_from:)
    left_out = left_out_parts(entries, entries.select { it.event_type == "UnitRetired" })
    inverted(entries).sum do |entry|
      next 0 if created_kind?(entry) || left_out.include?(entry)

      options = { effective_on: (effective_on || inverse_on(entry, apart_from:)).to_s, changed_back_id: entry.event_id }
      next undo_retirement(entry, options, entries, left_out.select { it.unit_id == entry.unit_id || it.other_unit_id == entry.unit_id }) if entry.event_type == "UnitRetired"

      if entry.event_type == "UnitCreated" && held_creation?(entry)
        undo_held_creation(entry)
      elsif entry.event_type == "UnitCreated"
        undo_unit_created(entry, options, entries, named: !effective_on.nil?, apart_from:)
      elsif entry.subject == "structure"
        undo_structure(entry, options, structure_kinds(entry, entries))
      elsif across?(entry)
        undo_move_across(entry, options, entries)
      else
        send(:"undo_#{entry.event_type.underscore}", entry, options)
      end
      0
    end
  end

  # Runs the write's own inverses on a structure loaded for this alone, so a page meets every refusal the
  # structure gives the write; nothing is stored.
  def trial_inverses!(entries, apart_from:)
    outer = [ @people, @structure ]
    @people = @structure = OrgGraph::ChangeBackTrial.new { trial_structure }
    trying { write_inverses(entries, effective_on: nil, apart_from:) }
  ensure
    @people, @structure = outer
  end

  # A page's rows each take a copy of the one structure it loaded, or load their own where it can't be copied.
  def trial_structure
    return @repository.load_structure if @trial_bytes == false

    @trial_bytes ||= Marshal.dump(loaded_structure)
    Marshal.load(@trial_bytes).tap { it.version = loaded_structure.version } # rubocop:disable Security/MarshalLoad -- bytes this handler dumped
  rescue TypeError
    @trial_bytes = false
    @repository.load_structure
  end

  # The structure refuses some changes with other errors than a RuntimeError; the write reports each as a page does.
  def as_refusal
    yield
  rescue StandardError => e
    raise e.message if OrgGraph::StructureAggregate::REFUSALS.include?(e.class)

    raise
  end

  # A retirement's units go first, each parent before its children, since each brings back its structure;
  # a structure's own change or a move between structures sends back the units it retyped as well.
  # Units the change created retire last, each child before its parent, once nothing else sits in them.
  def inverted(entries)
    retirements = entries.select { it.event_type == "UnitRetired" }
    if retirements.any?
      retyped = alongside_structures(entries, retirements).flat_map { structure_kinds(it, entries) }
      first = holding_back(entries, retirements)
      return first + retirements.sort_by { depth(unit_for(it.unit_id)) } +
             creations_last(entries.reject { |entry| entry.event_type != "MembershipEnded" && retirements.any? { retired_with?(entry, it) } }
                                   .reject { |entry| retyped.include?(entry) || first.include?(entry) }.uniq(&:event_id))
    end

    structure = entries.select { it.subject == "structure" }
    structure.presence || entries.select { across?(it) }.uniq(&:event_id).presence || creations_last(entries.uniq(&:event_id))
  end

  # Ordered by where each was created, which the inverses before them restore, not by where it sits today.
  def creations_last(entries)
    created, rest = entries.partition { it.event_type == "UnitCreated" }
    rest + created.sort_by { -creation_depth(it, created) }
  end

  def creation_depth(creation, created)
    parent = created.find { it.unit_id == creation.after&.dig("parent_id") }
    parent ? 1 + creation_depth(parent, created) : 0
  end

  def depth(unit) = unit&.parent ? 1 + depth(unit.parent) : 0

  def across?(entry) = entry.event_type == "UnitMoved" && entry.after.to_h.key?("conversion")

  # The rights the move back needs on the structure it leaves and the one it
  # joins, read without the lock; the write checks them again under it.
  def authorize_move_back_across!(entry)
    authorize_move_across!(loaded_structure.structure_left_by(entry.unit_id),
                           loaded_structure.structure_joined_beneath(entry.before["parent_id"]), *held_structures(entry), *held_above(entry))
  end

  def held_above(move)
    joined = held_structures(move).last or return []
    held_kinds(move).map { loaded_structure.structure_declared_above(joined, it.effective_on) }
  end

  # A held move changes structures on days today's tree doesn't show, so its change back needs the ones it recorded too.
  def held_structures(move) = held_kinds(move).any? ? recorded(move).data.values_at(:structure_left_id, :structure_joined_id) : []

  # The type changes a move held across a withdrawal wrote, which name it.
  def held_kinds(move)
    OrgUnitActivity.where(cause_id: move.cause_id, event_type: "UnitKindChanged").order(:position).to_a.uniq(&:event_id)
                   .select { recorded(it).data[:move_id] == move.event_id }
  end

  # Each unit goes back to the type it held before the move, on each day the move retyped it.
  def held_move_kinds(move)
    held_kinds(move).group_by(&:unit_id).transform_values do |changes|
      changes.map { { effective_on: it.effective_on.to_s, level_id: changes.first.before["level_id"], changed_back_id: it.event_id } }
    end
  end

  def recorded(entry) = recorded_id(entry.event_id)

  def recorded_id(event_id) = Rails.configuration.event_store.read.event(event_id)

  def loaded_structure = @loaded_structure ||= @repository.load_structure

  # What this handler read before the locks may have changed since, so the checks under them read afresh.
  # The event data it keeps by id never changes, so that stays.
  def forget_reads
    @cause_refusals = @loaded_structure = @trial_bytes = @absences = nil
  end

  def build_handlers(cause_id:)
    @people = OrgGraph::CommandHandler.new(actor: @actor, cause_id:, repository: @repository)
    @structure = OrgGraph::StructureCommandHandler.new(actor: @actor, cause_id:, repository: @repository)
  end

  # Takes the stream locks every ordinary write to these facts takes, the
  # structure's before any person's, so no change can land between the checks
  # and the inverses. A person's write shares the structure's, so a change-back
  # of people alone shares it too. The caller reads the entries afresh once
  # they are held.
  #
  # The people whose ends a retirement held back are found once the
  # structure's is held, since a leaving corrected under a retirement writes
  # its cap under the structure's shared lock.
  def lock(entries)
    entries = entries.to_a
    structure, person_ids = streams(entries).partition { |stream| stream == :structure }
    @repository.lock_structure(shared: structure.none?)
    capped = capped_people(entries)
    (person_ids | capped.to_a).sort.each { |person_id| @repository.lock_person(person_id) }
    streams(entries) | capped
  end

  # The ends each retirement held back: those in its own cause, and those a
  # leaving corrected while it stood, which name it.
  def caps_of(entries)
    entries.select { it.event_type == "UnitRetired" }.flat_map do |retirement|
      OrgUnitActivity.where(unit_id: retirement.unit_id, event_type: "MembershipEndMoved")
                     .where(position: retirement.position..).order(:position)
                     .select { capped_by(it) == retirement.event_id }
    end
  end

  def capped_people(entries) = caps_of(entries).to_set(&:person_id)

  # The cap events of the ends a retirement held back that a change back would leave.
  def kept_caps(retirement)
    caps_of([ retirement ]).map(&:person_id).uniq.flat_map do |person_id|
      @repository.load_person(person_id).caps_kept(retirement.unit_id, capped_by_id: retirement.event_id)
    end
  end

  def cap?(entry, entries)
    entry.event_type == "MembershipEndMoved" && entries.any? { it.event_type == "UnitRetired" && capped_by(entry) == it.event_id }
  end

  def capped_by(entry)
    (@capped_by ||= {}).fetch(entry.event_id) do
      @capped_by[entry.event_id] = Rails.configuration.event_store.read.event(entry.event_id).data[:capped_by_id]
    end
  end

  def streams(entries)
    entries.to_set { |entry| entry.subject.to_s.start_with?("membership:") ? entry.person_id : :structure }
  end

  # Rolls back an inverse the aggregate turned into something else, or skipped
  # because the fact already reads as it did before.
  def ensure_inverted!(entry, earlier:)
    types = OrgUnitActivity.where(changes_back_id: entry.event_id).where.not(event_id: earlier).distinct.pluck(:event_type)
    raise "Nothing to change back; it already reads as it did before" if types.empty?
    return unless entry.event_type == "MembershipMoved" && types != [ "MembershipMoved" ]

    raise "This person can't move back: they have left, or are already in that unit"
  end

  def ensure_reversible!(entries, apart_from:, named_day: nil)
    raise "Nothing to change back" if entries.empty?
    if apart_from && entries.any? { changed_back_still?(it) }
      raise ALREADY if entries.all? { changed_back_still?(it) }

      raise "Part of this change has already been changed back; change the rest back one entry at a time"
    end
    raise WITHDREW_RESTORED if entries.any? { withdrew_later_restoration?(it) }
    raise "This changed back a unit created across a withdrawal, so create it again instead" if entries.any? { unmade_held_creation?(it) }

    causes = OrgUnitActivity.where(cause_id: entries.map(&:cause_id))
    move_causes = causes.where(event_type: "UnitMoved").where("after ? 'conversion'").distinct.pluck(:cause_id)
    status_causes = causes.where(event_type: OrgUnitActivity::STATUSES).distinct.pluck(:cause_id)
    retired_in_cause = causes.where(event_type: "UnitRetired").to_a
    structure_causes = causes.where(subject: "structure").reject { |change| retired_in_cause.any? { retired_with?(change, it) } }
                             .map(&:cause_id).uniq
    retirements = entries.select { it.event_type == "UnitRetired" }
    structure = entries.find { it.subject == "structure" }
    withdrawn = retirements.any? ? entries.select { it.subject == "structure" } : [ structure ]
    move = entries.find { across?(it) }
    ensure_redone_reversible!(entries.reject { cap?(it, retirements) }, named_day:) if apart_from
    entries.select { it.event_type == "UnitCreated" }.each { ensure_creation_reversible!(it, retirements, entries, apart_from:, named_day:) }
    if retirements.any?
      ensure_retirement_reversible!(retirements, entries, apart_from:)
    elsif structure
      ensure_structure_reversible!(structure, entries, apart_from:)
    elsif !move && entries.any? { it.event_type == "UnitCreated" }
      ensure_creations_retire!(entries, apart_from:, named_day:)
    end
    ensure_move_reversible!(move, entries, apart_from:) if move && !structure

    entries.each do |entry|
      next if cap?(entry, retirements)
      if retirements.none? && retired_in_cause.any? { it.cause_id == entry.cause_id && (touches?(entry, it.unit_id) || placed_by?(entry, it)) }
        raise whole_refusal(entry.cause_id, WHOLE_RETIREMENT)
      end
      raise ALREADY if entry.changed_back? && !entry.redone?
      retired = retired_since(entry, retirements)
      raise retired_since_refusal(retired) if retired
      if entry.changed_back? && !apart_from
        raise "This was restored after its change back; change that restoration back instead"
      end
      raise whole_structure_refusal(entry.cause_id) if !structure && structure_causes.include?(entry.cause_id)
      raise whole_refusal(entry.cause_id, WHOLE_MOVE) if !move && move_causes.include?(entry.cause_id)
      raise GRANT if entry.grant?
      raise created_with_refusal(entry) if created_kind?(entry) && entries.none? { it.event_id == recorded(entry).data[:created_id] }
      raise STATUS if entry.status? || status_causes.include?(entry.cause_id)
      raise "#{part_name(entry)} can't be changed back" unless withdrawn.include?(entry) || entry.reversible?
      raise supplied_elsewhere(entry, retirements.any?) unless espalia?(entry) || retirement_end_espalia_restores?(entry, retirements)
    end
    passing_over = passed_over(entries, apart_from:)
    replaced = entries.reject { cap?(it, retirements) }.lazy.filter_map { it.next_change(apart_from:, passing_over:) }.first
    raise later_refusal(replaced) if replaced
    raise "This moved the day they joined earlier, which can't be undone yet" if entries.any? { |entry| moved_start_earlier?(entry) }

    trial_inverses!(entries, apart_from:) if @previewing && retirements.none?
  end

  # A creation changes back with the rest of its request, and only while nothing else has changed the unit.
  def ensure_creation_reversible!(creation, retirements, entries, apart_from:, named_day:)
    own = held_creation?(creation) ? created_kinds(creation).map(&:event_id) : []
    if !apart_from && OrgUnitActivity.caused_by(creation.cause_id).where.not(event_id: [ creation.event_id, *own ]).reject { changed_back_still?(it) }.any?
      raise whole_refusal(creation.cause_id, WHOLE_CREATION)
    end
    name = unit_name(unit_for(creation.unit_id))
    raise "#{name} has changed since it was created, so its creation can't be changed back" if changed_since_created?(creation, entries)
    if held_creation?(creation)
      date = creation.effective_on.to_date
      return if named_day.nil?
      raise "A creation held across a withdrawal changes back on its own date, #{date.iso8601}" unless named_day.to_date == date
      return unless entries.any? { !created_kind?(it) && it.effective_on.to_date > date }

      raise "Name no date: this request also changed things after #{date.iso8601}, and each part changes back on its own day"
    end

    earliest = creation_retired_on(creation, entries, apart_from:)
    return unless named_day && named_day.to_date < earliest

    raise "#{name} can't retire before #{earliest.iso8601}, the last change this undoes"
  end

  # A row on the unit, or on a unit placed in or out of it, from outside the request and its change backs;
  # or a sub-unit, live or retired, the request didn't place there.
  def changed_since_created?(creation, entries)
    request = OrgUnitActivity.caused_by(creation.cause_id).unscope(:order).distinct.pluck(:event_id)
    chain = request + OrgUnitActivity.change_backs_of(request)
    outside = OrgUnitActivity.where(unit_id: creation.unit_id)
                             .or(OrgUnitActivity.where("before->>'parent_id' = :id OR after->>'parent_id' = :id", id: creation.unit_id))
                             .where.not(cause_id: creation.cause_id)
    return true if outside.where(changes_back_id: nil).or(outside.where.not(changes_back_id: chain)).exists?

    placed = entries.select { %w[UnitCreated UnitMoved].include?(it.event_type) && it.after&.dig("parent_id") == creation.unit_id }
    OrgUnit.where(parent_id: creation.unit_id).where.not(id: placed.map(&:unit_id)).exists?
  end

  # No earlier than the last inverse that touches the unit, the retirement of a sub-unit the request created,
  # or a part of the request already changed back on its own, whose change back the unit keeps as its last change.
  # A unit the request also retired goes on its first day, as its later changes go on theirs, unless something
  # else keeps a later day: a sub-unit the request created that stays live past its own first day, or a part
  # already changed back on its own. Its later changes that go back on their own day add no day even then.
  def creation_retired_on(creation, entries, apart_from:)
    unit_id = creation.unit_id
    first_day = creation.effective_on.to_date
    retirements = entries.select { it.event_type == "UnitRetired" && it.unit_id == unit_id }
    touches = lambda do |row|
      next false if retirements.any? { retired_with?(row, it) }

      [ row.unit_id, row.other_unit_id, row.before&.dig("parent_id"), row.after&.dig("parent_id") ].include?(unit_id)
    end
    children = entries.select { it.event_type == "UnitCreated" && it.after&.dig("parent_id") == unit_id }
    done = OrgUnitActivity.caused_by(creation.cause_id).select(&touches).map(&:event_id) - entries.map(&:event_id)
    kept = standing_change_backs(done).map(&:effective_on)
    retired_children = children.to_h { [ it, creation_retired_on(it, entries, apart_from:) ] }
    unmade = retirements.any? && kept.all? { it.to_date <= first_day } &&
             entries.select(&touches).all? { undone_on_own_day?(it, entries, apart_from:) } &&
             retired_children.all? { |child, on| on == child.effective_on.to_date }
    return first_day if unmade

    standing = entries.select(&touches)
    standing = standing.reject { undone_on_own_day?(it, entries, apart_from:) } if retirements.any?
    [ first_day, *standing.map { inverse_on(it, apart_from:) }, *kept, *retired_children.values ].max
  end

  # One the trials skip, as replaced since or retired beneath, leaves its day for the check that names why.
  def undone_on_own_day?(entry, entries, apart_from:)
    inverse_on(entry, apart_from:).to_date == entry.effective_on.to_date &&
      !retired_since(entry, entries.select { it.event_type == "UnitRetired" }) && entry_latest?(entry, entries, apart_from:)
  end

  # The change backs of parts already changed back on their own that still stand: a withdrawn one leaves no day.
  def standing_change_backs(part_ids)
    part_ids.flat_map do |part_id|
      chain = OrgUnitActivity.where(event_id: [ part_id, *OrgUnitActivity.change_backs_of([ part_id ]) ])
                             .order(:position).uniq(&:event_id)
      withdrawn = OrgGraph::Withdrawal.withdrawn(chain.map { [ it.event_id, it.effective_on, it.changes_back_id ] })
      chain.reject { it.event_id == part_id || withdrawn.include?(it.event_id) }
    end
  end

  # Moves the request's units back on a structure loaded for this alone, then retires the units it created,
  # so the preview meets the write's own refusals; the trial is never stored.
  def ensure_creations_retire!(entries, apart_from:, named_day:)
    trial = @repository.load_structure
    created = entries.select { it.event_type == "UnitCreated" }.map(&:unit_id)
    inverted(entries).each do |entry|
      next if created_kind?(entry)

      options = { effective_on: (named_day || inverse_on(entry, apart_from:)).to_s, changed_back_id: entry.event_id }
      next trial_held_creation_back!(trial, entry) if entry.event_type == "UnitCreated" && held_creation?(entry)

      case entry.event_type
      when "UnitMoved" then trial.move_unit(entry.unit_id, entry.before["parent_id"], **options)
      when "UnitKindChanged" then trial.change_unit_kind(entry.unit_id, entry.before["level_id"], **options)
      when *TRACED_DETAILS then created.include?(entry.unit_id) && trial_detail_back(trial, entry, options)
      when "UnitCreated"
        trial.retire_unit(entry.unit_id, effective_on: (named_day || creation_retired_on(entry, entries, apart_from:)).to_s,
                                         changed_back_id: entry.event_id)
      end
    end
  rescue *OrgGraph::StructureAggregate::REFUSALS => e
    raise e.message
  end

  # A rename or owner change undone on its own day withdraws it, so a trial retirement on the unit's first day
  # reads the unit as the change back leaves it. Only units the request created retire, so only theirs are tried.
  def trial_detail_back(trial, entry, options)
    case entry.event_type
    when "UnitRenamed" then trial.rename_unit(entry.unit_id, entry.before["name"], **options)
    when "UnitOwnerAdded" then trial.remove_unit_owner(entry.unit_id, entry.person_id, **options)
    when "UnitOwnerRemoved" then trial.add_unit_owner(entry.unit_id, entry.person_id, **options)
    end
  end

  # A unit retired through a succession stays retired, as its successors carry on from it.
  def ensure_retirement_reversible!(retirements, entries, apart_from:)
    succeeded = retirements.find { it.after.to_h["succession_id"] }
    raise "#{unit_name(unit_for(succeeded.unit_id))} was retired through a succession, so it can't come back" if succeeded
    # Named before any reason a provider's own part would give, which no one in Espalia can act on.
    supplied = entries.select { !espalia?(it) && !cap?(it, retirements) && !retirement_end_espalia_restores?(it, retirements) }
    raise supplied_elsewhere(supplied.find(&:person_id) || supplied.first, true) if supplied.any?
    raise whole_refusal(retirements.first.cause_id, WHOLE_RETIREMENT) unless apart_from
    retirements.each do |retirement|
      parent = unit_for(retirement.unit_id)&.parent
      next unless parent&.retired? && retirements.none? { it.unit_id == parent.id }

      raise retired_refusal(parent, too: true)
    end
    retirements.each do |retirement|
      next unless unit_for(retirement.unit_id)&.held_by_espalia?

      refusal = loaded_structure.supplied_since_retirement_refusal(retirement.unit_id)
      raise refusal if refusal
    end
    # Read here, a withdrawal's own refusal or fault reaches the page as itself, not through the trial's.
    retirements.each { withdrawal_of(it) }
    retirements.each do |retirement|
      next unless OrgMembership.exists?(unit_id: retirement.unit_id)

      raise "Someone is still a member of #{unit_name(unit_for(retirement.unit_id))} from before its retirement, " \
            "so the retirement can't be changed back"
    end
    left_out = left_out_ends(entries, retirements)
    entries.each do |entry|
      next unless entry.event_type == "MembershipEnded" && left_out.exclude?(entry)

      raise absence_refusal(entry) if absence_since?(entry)
    end
    alongside(entries, retirements).each do |entry|
      next if entry.reversible? && entry.subject != "structure" && !across?(entry)
      next if entry.subject == "structure" && !(entry.before && entry.after)

      raise same_change_refusal(entry)
    end
    structures = alongside_structures(entries, retirements)
    retyped = structures.flat_map { structure_kinds(it, entries) }
    reshaped = alongside(entries, retirements).select do |entry|
      (structures.include?(entry) || (RESHAPES.include?(entry.event_type) && retyped.exclude?(entry))) &&
        !retired_since(entry, retirements) && entry_latest?(entry, entries, apart_from:)
    end
    ensure_retirements_return!(retirements, reshaped.sort_by(&:position).reverse, entries, apart_from:)
  end

  def entry_latest?(entry, entries, apart_from:) = entry.latest?(apart_from:, passing_over: passed_over(entries, apart_from:))

  # A structure declared or withdrawn on a unit the request didn't retire.
  def alongside_structures(entries, retirements) = alongside(entries, retirements).select { it.subject == "structure" }

  # Tries the write's own checks on a structure loaded for this alone; the trial is never stored.
  def ensure_retirements_return!(retirements, reshaped, entries, apart_from:)
    failing = nil
    trial = @repository.load_structure
    first = holding_back(entries, retirements) & reshaped
    first.each do |entry|
      trial_structure_back(trial, entry, { effective_on: inverse_on(entry, apart_from:).to_s, changed_back_id: entry.event_id },
                           structure_kinds(entry, entries))
    end
    reshaped -= first
    retirements.sort_by { depth(unit_for(it.unit_id)) }.each do |retirement|
      next unless unit_for(retirement.unit_id)&.held_by_espalia?

      failing = reshaped.find { it.subject == "structure" && holds_back?(trial, retirement, it) }
      trial.change_retirement_back(retirement.unit_id, effective_on: retirement.effective_on.to_s,
                                                       changed_back_id: retirement.event_id, **structure_back(retirement, entries))
    end
    structures = reshaped.select { it.subject == "structure" }
    reshaped.uniq(&:event_id).reject { created_kind?(it) }.each do |entry|
      failing = structures.find { reshaped_by?(entry, it, trial, entries) }
      options = { effective_on: inverse_on(entry, apart_from:).to_s, changed_back_id: entry.event_id }
      next trial_structure_back(trial, entry, options, structure_kinds(entry, entries)) if entry.subject == "structure"
      next trial.move_unit(entry.unit_id, entry.before["parent_id"], **options) if entry.event_type == "UnitMoved"

      trial.change_unit_kind(entry.unit_id, entry.before["level_id"], **options)
    end
    failing = nil
    created = alongside(entries, retirements).select { it.event_type == "UnitCreated" }.map(&:unit_id)
    inverted(entries).select { TRACED_DETAILS.include?(it.event_type) && created.include?(it.unit_id) }.each do |entry|
      trial_detail_back(trial, entry, { effective_on: inverse_on(entry, apart_from:).to_s, changed_back_id: entry.event_id })
    end
    creations_last(alongside(entries, retirements).select { it.event_type == "UnitCreated" }).each do |creation|
      next trial_held_creation_back!(trial, creation) if held_creation?(creation)

      trial.retire_unit(creation.unit_id, effective_on: creation_retired_on(creation, entries, apart_from:).to_s, changed_back_id: creation.event_id)
    end
  rescue StandardError => e
    if OrgGraph::StructureAggregate::REFUSALS.include?(e.class)
      reason = failing ? kinds_refusal(failing, entries, apart_from:) : e.message
      shapes = reason.nil? || reason.end_with?(REPLACED) || UNACTIONABLE.any? { reason.match?(it) }
      raise reason unless shapes || reason.match?(DATED)

      raise later_shape_refusal(retirements, failing, entries, structures_of: reason) || undated(reason) unless shapes

      raise later_shape_refusal(retirements, failing, entries) ||
            (retyped_parent_refusal(retirements, entries) unless failing) || undated(reason) || same_change_refusal(failing)
    end
    # A failed statement has ended the page's snapshot; the feed retries it.
    raise if !@previewing || e.is_a?(ActiveRecord::ActiveRecordError) || e.is_a?(ProjectionVersion::Rebuilding)

    Rails.error.report(e, handled: true)
    raise NOT_NOW
  end

  # Another request's standing change, made in Espalia, next to what the trial put back, which the date the change
  # back takes can't step over: to a retired unit's parent or children, or to the failing structure's own units.
  def later_shape_refusal(retirements, failing, entries, structures_of: nil)
    structure_id = failing&.subject == "structure" ? failing.unit_id : nil
    later = later_shapes(retirements, structure_id, entries)
    later = if structures_of
              later.select { it.event_type == "TaxonomyDefined" && structures_of.start_with?("#{unit_name(unit_for(it.unit_id)).upcase_first}'s structure ") }
    else
              later.reject { it.event_type == "TaxonomyDefined" }
    end
    return if later.empty?

    later = later.find { it.event_type == "UnitMoved" && it.cause_id == later.last.cause_id } || later.last
    unit = unit_for(later.unit_id)
    return retired_refusal(unit) if later.event_type == "UnitRetired"

    owner = "#{unit_name(unit_for(structure_id))}'s" if structure_id
    held = owner ? "#{owner} structure" : "the retirement"
    first = later.event_type == "UnitCreated" ? "move or retire #{unit_name(unit)} first" : "change that back first"
    "#{since(later, unit, owner, structure_id)}, so #{held} can't be changed back; #{first}"
  end

  def later_refusal(later)
    source = " in #{HrisConfig.provider_label(later.provider)}" unless espalia?(later)
    "#{later_name(later)}#{source} on #{later.effective_on}#{REPLACED}"
  end

  def later_name(later)
    unit = unit_name(unit_for(later.unit_id))
    return "Changing back a change to #{unit}" if later.changes_back_id
    case later.event_type
    when "UnitRenamed" then "Renaming #{unit}"
    when "UnitMoved" then "Moving #{unit}"
    when "UnitRetired" then "Retiring #{unit}"
    when "UnitOwnerAdded" then "Adding an owner to #{unit}"
    when "UnitOwnerRemoved" then "Removing an owner from #{unit}"
    when "MembershipSet", "MembershipEnded", "MembershipMoved" then "A change to someone's membership of #{unit}"
    else part_name(later)
    end
  end

  # A change back takes the original's own date, so a reason that asks for another one says only what stands in the way.
  def undated(reason) = reason&.sub(DATED, ", so this can't be changed back")

  # A retirement recorded earlier but dated on or after the request's still stands in the way, and its refusal
  # says nothing of "since".
  def later_shapes(retirements, structure_id, entries)
    rows = OrgUnitActivity.where(event_type: LATER_SHAPES, changed_back_by_id: nil, changes_back_id: nil,
                                 provider: [ ESPALIA, nil ]).where.not(cause_id: entries.map(&:cause_id))
    near = if structure_id
             rows.where(unit_id: [ structure_id, *OrgUnit.where(parent_id: structure_id).ids ])
                 .or(rows.where("after ->> 'parent_id' = ?", structure_id))
    else
             retired_ids = retirements.map(&:unit_id)
             rows.where(unit_id: [ *OrgUnit.where(id: retired_ids).pluck(:parent_id).compact,
                                   *OrgUnit.where(parent_id: retired_ids).ids ])
                 .or(rows.where(event_type: "TaxonomyDefined", unit_id: ancestor_ids(retired_ids)))
    end
    governing = structure_id ? [ structure_id ] : ancestor_ids(retirements.map(&:unit_id))
    near.where(position: (entries.map(&:position).max + 1)..)
        .or(near.where(event_type: "UnitRetired", effective_on: retirements.map(&:effective_on).min..))
        .order(:position).reject { it.event_type == "TaxonomyDefined" && governing.exclude?(it.unit_id) }
  end

  # A unit with no structure of its own answers to the nearest one above, so every unit above can govern.
  def ancestor_ids(unit_ids)
    above = []
    parents = OrgUnit.where(id: unit_ids).pluck(:parent_id).compact
    until parents.empty?
      above.concat(parents)
      parents = OrgUnit.where(id: parents).pluck(:parent_id).compact - above
    end
    above.uniq
  end

  def since(later, unit, owner, structure_id)
    name = unit_name(unit)
    case later.event_type
    when "UnitMoved"
      structure_id && later.after&.dig("parent_id") == structure_id ? "#{name} joined #{owner} units since" : "#{name} moved since"
    when "UnitKindChanged" then "#{name}'s type changed since"
    when "UnitCreated" then owner ? "#{name} was added to #{owner} units since" : "#{name} was added since"
    when "TaxonomyDefined" then later.after ? "#{name}'s structure changed since" : "#{name}'s structure was withdrawn since"
    else "#{name} changed since"
    end
  end

  # A type change the request made to a retired unit's parent, or a unit above it, which the retired unit returns beneath.
  def retyped_parent_refusal(retirements, entries)
    retyped = alongside(entries, retirements).find do |entry|
      entry.event_type == "UnitKindChanged" && retirements.any? { beneath?(unit_for(it.unit_id), entry.unit_id) }
    end
    same_change_refusal(retyped) if retyped
  end

  # Structures the request changed after a retirement, nearest above a unit it retired, which would keep that unit
  # from coming back; they go back first, latest first. Undoing one can leave the next structure out the nearest.
  # A structure the request changed again, or changed a unit at or beneath after, keeps the order it was written in.
  def holding_back(entries, retirements)
    structures = alongside_structures(entries, retirements).uniq(&:event_id)
    movable = structures.select do |structure|
      structures.one? { it.unit_id == structure.unit_id } && entries.none? { reshaped_after?(it, structure, entries) }
    end
    held = []
    loop do
      found = movable.select { |structure| retirements.any? { holds_back?(loaded_structure, it, structure, passing: held) } } - held
      break held if found.empty?

      held.concat(found)
    end
    structures & held
  end

  def reshaped_after?(entry, structure, entries)
    return false unless entry.position > structure.position && %w[UnitMoved UnitRetired UnitKindChanged].include?(entry.event_type)
    return false if structure_kinds(structure, entries).include?(entry)

    [ entry.unit_id, entry.before&.dig("parent_id") ].compact.any? do |unit_id|
      unit_id == structure.unit_id || beneath?(unit_for(unit_id), structure.unit_id)
    end
  end

  # Whether the structure's change keeps the retired unit from coming back on its date: the nearest structure above it,
  # changed later. One dated by then came before the retirement, which a change above can't follow on the same day.
  # Structures `passing` go back before it, so the walk passes over them.
  def holds_back?(trial, retirement, structure, passing: [])
    structure.effective_on > retirement.effective_on &&
      nearest_structure?(trial, retirement.unit_id, structure.unit_id, passing: passing.map(&:unit_id))
  end

  def nearest_structure?(trial, unit_id, structure_unit_id, passing: [])
    declared = trial.declared_structures.except(*passing)
    above = trial.unit(unit_id)&.parent_id
    above = trial.unit(above)&.parent_id until above.nil? || above == structure_unit_id || declared.key?(above)
    above == structure_unit_id
  end

  # Whether the structure's change is what the entry's own change back rests on: the structure itself, or a
  # type change it made, read also where the trial has the unit. A move fails on its own reason.
  def reshaped_by?(entry, structure, trial, entries)
    return true if entry == structure || structure_kinds(structure, entries).include?(entry)
    return false unless entry.event_type == "UnitKindChanged" && converted_by?(entry, structure)

    unit = trial.unit(entry.unit_id)
    unit = trial.unit(unit.parent_id) while unit&.parent_id && unit.parent_id != structure.unit_id
    unit&.parent_id == structure.unit_id
  end

  # The reason a type change the structure made gives for not coming back, which would otherwise read as the structure's.
  def kinds_refusal(structure, entries, apart_from:)
    return unless structure.subject == "structure"

    passing_over = passed_over(entries, apart_from:)
    moved_out_refusal(structure, entries) ||
      structure_kinds(structure, entries).lazy.filter_map { it.next_change(apart_from:, passing_over:) }.first&.then { later_refusal(it) }
  end

  # A unit the structure retyped that a later move took out from beneath it, which its type change can't follow back.
  def moved_out_refusal(structure, entries)
    moved = entries.select { it.event_type == "UnitMoved" }.map(&:unit_id)
    stray = structure_kinds(structure, entries).find do |kind|
      moved.exclude?(kind.unit_id) && !beneath?(unit_for(kind.unit_id), structure.unit_id)
    end
    "#{unit_name(unit_for(stray.unit_id))} no longer sits beneath #{unit_name(unit_for(structure.unit_id))}" if stray
  end

  def same_change_refusal(entry) = "#{part_name(entry)} came in the same change and can't be changed back, so neither can the retirement"

  # People stay unnamed, as the refusal reaches anyone who sees the unit's activity.
  def part_name(entry)
    unit = unit_name(unit_for(entry.unit_id))
    case entry.event_type
    when "OrgGraphEditorAdded" then "Adding an Org Graph editor"
    when "OrgGraphEditorRemoved" then "Removing an Org Graph editor"
    when "PersonLeft" then "Marking someone as left"
    when "PersonReturned" then "Marking someone as returned"
    when "UnitCreated" then "Creating #{unit}"
    when "UnitReinstated" then "Bringing #{unit} back"
    when "UnitSucceeded" then "A succession involving #{unit}"
    when "UnitHandedOver" then "Handing #{unit} over to another source"
    when "MembershipEndMoved" then "Moving someone's last day in #{unit}"
    when "TaxonomyDefined" then "A change to #{unit}'s structure"
    when "UnitMoved" then "Moving #{unit} into another structure"
    when "UnitKindChanged" then "A change to #{unit}'s type"
    else entry.unit_id ? "#{entry.event_type.titleize} for #{unit}" : entry.event_type.titleize
    end
  end

  # The unit, or the parent a move would put it back beneath, retired since.
  def retired_since(entry, retirements)
    [ entry.unit_id, entry.before&.dig("parent_id") ].compact.uniq.filter_map { unit_for(it) }
                                                       .find { |unit| unit.retired? && retirements.none? { it.unit_id == unit.id } }
  end

  def retired_since_refusal(unit) = retired_refusal(unit)

  # A retired unit comes back only the way it went.
  def retired_refusal(unit, too: false)
    retirement = OrgUnitActivity.where(unit_id: unit.id, event_type: "UnitRetired").order(:position).last
    if retirement&.after.to_h["succession_id"]
      "#{unit_name(unit)} was retired through a succession, so it can't come back"
    elsif retirement && !espalia?(retirement)
      "#{HrisConfig.provider_label(retirement.provider)} retired #{unit_name(unit)}, so it can't come back"
    else
      "#{unit_name(unit)} is retired#{' too' if too}, so change its retirement back first"
    end
  end

  # A change that can't come back while the unit stays retired.
  def touches?(entry, unit_id) = entry.unit_id == unit_id || entry.before&.dig("parent_id") == unit_id

  # The place a merge gave someone in its successor when their HRIS couldn't
  # follow is part of the retirement: alone, its change back leaves them in no team.
  def placed_by?(entry, retirement)
    entry.event_type == "MembershipSet" && Array(recorded(retirement).data[:successor_ids]).include?(entry.unit_id)
  end

  def alongside(entries, retirements) = entries.reject { |entry| retirements.any? { retired_with?(entry, it) } }

  # A part changed back alone, and not redone since, is passed over; one redone is due like any other.
  def still_due(entries, apart_from:)
    retirements = entries.select { it.event_type == "UnitRetired" }
    return entries unless apart_from && retirements.any?

    entries - alongside(entries, retirements).select { changed_back_still?(it) }
  end

  # The parts {#still_due} left out, and every change back traced to a part, whose own change
  # backs then don't count as later changes.
  def passed_over(entries, apart_from:)
    return [] unless apart_from

    left_out = OrgUnitActivity.where(cause_id: apart_from).where.not(event_id: entries.map(&:event_id)).distinct.pluck(:event_id)
    parts = left_out + entries.map(&:event_id)
    parts + OrgUnitActivity.change_backs_of(parts)
  end

  def changed_back_still?(entry) = entry.changed_back? && !entry.redone?

  # History folds an owner or a membership again once its withdrawal is withdrawn, but steps through any other
  # fact, so it can't bring back a unit change that stood among the withdrawn part's steps.
  def withdrew_later_restoration?(entry)
    return false if OrgGraph::Projections::History::REFOLDED.any? { it.name.demodulize == entry.event_type }

    target = entry.changes_back_id && OrgUnitActivity.find_by(event_id: entry.changes_back_id)
    return false unless target&.effective_on == entry.effective_on

    ids = [ target.event_id, *OrgUnitActivity.change_backs_of([ target.event_id ]) ] -
          [ entry.event_id, *OrgUnitActivity.change_backs_of([ entry.event_id ]) ]
    log = OrgUnitActivity.where(event_id: ids).order(:position).map { [ it.event_id, it.effective_on, it.changes_back_id ] }.uniq
    (ids - [ target.event_id ] - OrgGraph::Withdrawal.withdrawn(log).to_a).any?
  end

  # A redone part's inverse takes effect from the first day its value is in force again, so no step outlasts it.
  # One dated apart from its change back can't be matched on any later day, so its inverse withdraws it, and the
  # change backs traced to it, on its own day.
  def inverse_on(entry, apart_from:)
    return entry.effective_on unless apart_from && entry.redone? && !entry.dated_apart?

    entry.in_force_from
  end

  # In force from before its own day, the inverse would overrule what the fact read before the part.
  def redone_earlier?(entry) = entry.redone? && entry.in_force_from < entry.effective_on

  # In force only from a later day, its inverse moves to that day, which would leave another part's value
  # on the same fact in force between the two.
  def redone_later_beside?(entry, entries)
    entry.redone? && entry.in_force_from > entry.effective_on &&
      entries.any? { it.event_id != entry.event_id && same_fact?(it, entry) }
  end

  # A named day on or after its last stretch in force undoes that stretch, so only an undated change back is refused.
  def out_of_force_for?(entry, named_day)
    entry.redone? && entry.out_of_force_again? && (named_day.nil? || entry.in_force_again_from.nil?)
  end

  # Before any trial reads a restored part's days, which a part these refuse doesn't have.
  def ensure_redone_reversible!(entries, named_day:)
    entries.select(&:redone?).each do |entry|
      raise out_of_force_refusal(entry) if out_of_force_for?(entry, named_day)
      raise redone_earlier_refusal(entry) if redone_earlier?(entry)
      raise redone_later_refusal(entry) if redone_later_beside?(entry, entries)

      restored_on = restored_after_inverse(entry, named_day)
      raise restored_after_refusal(entry, restored_on) if restored_on
    end
  end

  # Dated on its own day, named or not, a move's or type change's inverse withdraws it and every step traced to it.
  # Any other named day withdraws nothing, so a step in the part's chain dated after that day would stay standing.
  def restored_after_inverse(entry, named_day)
    return unless named_day && %w[UnitMoved UnitKindChanged].include?(entry.event_type)
    return if withdrawn_on_own_day?(entry, named_day)

    latest = entry.change_backs.map(&:effective_on).max
    latest if latest > named_day.to_date
  end

  def withdrawn_on_own_day?(entry, named_day)
    %w[UnitMoved UnitKindChanged].include?(entry.event_type) && named_day.to_date == entry.effective_on
  end

  # Named on its own day, a change back of a chain with a withdrawn withdrawal withdraws the whole chain; any later
  # day the brought-back rule leaves is its latest step's, which a restoration counted after it can't take.
  def ensure_on_or_after_restorations!(entries, effective_on)
    restored = entries.select { it.redone? && it.in_force_again_from && !withdrawn_on_own_day?(it, effective_on) }
                      .reject { it.effective_on == effective_on.to_date && withdrawal_withdrawn_in_chain?(it) }
                      .max_by { counted_again_from(it) }
    return unless restored && effective_on.to_date < counted_again_from(restored)
    raise out_of_force_refusal(restored) if withdrawal_withdrawn_in_chain?(restored)

    raise "A change to #{unit_name(unit_for(restored.unit_id))} is in force again from " \
          "#{counted_again_from(restored).iso8601}, so change this back on that day or later"
  end

  # Dated history brings back what a withdrawal took once that withdrawal is itself withdrawn, at any depth. On such
  # a chain a change back dated after its latest step's own day but before the last step history dates would undo
  # the fact under a restoration history still counts, so only those days are refused. Any other kind of change
  # keeps to its latest step's own day.
  def ensure_on_or_after_brought_back!(entries, effective_on)
    entries.each do |entry|
      next unless withdrawal_withdrawn_in_chain?(entry)

      latest = entry.change_backs.last || entry
      day = effective_on.to_date
      next if day == latest.effective_on

      root = chain_root(entry)
      floor = [ root.last_dated_on, latest.effective_on ].compact.max if later_day_settles?(root)
      next if floor && day >= floor

      days = if floor.nil? then "on #{latest.effective_on.iso8601}"
      elsif floor == latest.effective_on then "on #{floor.iso8601} or later"
      else "on #{latest.effective_on.iso8601}, on #{floor.iso8601} or later"
      end
      raise "A change to #{unit_name(unit_for(entry.unit_id))} had a change back withdrawn and brought back, so change " \
            "this back #{days}, or name no day"
    end
  end

  # The kinds of change whose later-day change back on such a chain is shown to settle as dated history does.
  SETTLES_ON_LATER_DAY = %w[MembershipSet UnitOwnerRemoved UnitRenamed UnitMoved].freeze
  private_constant :SETTLES_ON_LATER_DAY

  def later_day_settles?(root) = SETTLES_ON_LATER_DAY.include?(root.event_type) && !across?(root)

  def chain_root(entry)
    root = entry
    while root.changes_back_id && (target = OrgUnitActivity.find_by(event_id: root.changes_back_id))
      root = target
    end
    root
  end

  def withdrawal_withdrawn_in_chain?(entry)
    root = entry
    while root.changes_back_id && (target = OrgUnitActivity.find_by(event_id: root.changes_back_id))
      root = target
    end
    rows = OrgUnitActivity.where(event_id: [ root.event_id, *OrgUnitActivity.change_backs_of([ root.event_id ]) ]).index_by(&:event_id)
    withdraws = ->(row) { (target = row && rows[row.changes_back_id]) && target.effective_on == row.effective_on }
    rows.each_value.any? { withdraws.(it) && withdraws.(rows[it.changes_back_id]) }
  end

  # Dated history counts an ending or a removal restored on a later day from the day after its restoration.
  def counted_again_from(entry)
    next_day = entry.dated_apart? && OrgUnitActivity::DATED_NEXT_DAY.include?(entry.event_type)
    next_day ? entry.in_force_again_from + 1 : entry.in_force_again_from
  end

  def same_fact?(entry, other)
    entry.subject == other.subject && [ entry.unit_id, entry.other_unit_id ].compact.intersect?([ other.unit_id, other.other_unit_id ].compact)
  end

  def out_of_force_refusal(entry)
    "A change to #{unit_name(unit_for(entry.unit_id))} was changed back and restored on other days, so one change " \
      "back can't undo it; change its restoration back first"
  end

  def redone_earlier_refusal(entry)
    "A change to #{unit_name(unit_for(entry.unit_id))} was changed back, then restored from a day before it; " \
      "change that back first"
  end

  def redone_later_refusal(entry)
    "A change to #{unit_name(unit_for(entry.unit_id))} was changed back, then restored from a later day, and " \
      "another part of this change made the same change; change that back first"
  end

  def restored_after_refusal(entry, restored_on)
    "A change to #{unit_name(unit_for(entry.unit_id))} was changed back and restored on #{restored_on.iso8601}, " \
      "after the day this would change it back on, so change this back on that day or later, or with no day named"
  end

  def trial_structure_back(trial, entry, options, kinds)
    kinds = kind_restores(kinds)
    return trial.change_declaration_back(entry.unit_id, kinds:, **options) if entry.after

    levels = Rails.configuration.event_store.read.event(entry.event_id).data[:previous_levels]
    trial.change_withdrawal_back(entry.unit_id, levels:, kinds:, **options)
  end

  # The type changes a structure's own change made to the units beneath it, as {#ensure_move_reversible!} reads a move's.
  def structure_kinds(structure, entries)
    entries.select do |kind|
      kind.event_type == "UnitKindChanged" && converted_by?(kind, structure) && published_with?(kind, structure, entries)
    end.uniq(&:event_id)
  end

  # The aggregate appends a structure's type changes straight after it, as TeamPlanning::Drift#heads_of reads them.
  def published_with?(kind, structure, entries)
    entries.select { it.event_type != "UnitKindChanged" && it.position < kind.position }.max_by(&:position)&.event_id == structure.event_id
  end

  def converted_by?(kind, structure)
    conversion, restored = conversion_of(structure)
    conversion[kind.before&.dig("level_id").to_s] == kind.after&.dig("level_id") || restored.include?(kind.changes_back_id)
  end

  def conversion_of(structure)
    (@conversions ||= {})[structure.event_id] ||= [
      Rails.configuration.event_store.read.event(structure.event_id).data[:conversion].to_h.transform_keys(&:to_s),
      restored_kind_ids(structure)
    ]
  end

  def beneath?(unit, ancestor_id) = unit&.parent_id.present? && (unit.parent_id == ancestor_id || beneath?(unit.parent, ancestor_id))

  # Bringing a membership back covers every day after its end, so it refuses unless the history holds the
  # person employed on each of them. It folds their events as the history does, so it reads the same days.
  # Someone the Org Graph holds no status for refuses nothing. Read once per
  # end until {#forget_reads}, so the page's note and the write agree.
  #
  # @return [Boolean]
  def absence_since?(entry)
    @absences ||= {}
    @absences.fetch(entry.event_id) { @absences[entry.event_id] = read_absence_since?(entry) }
  end

  def read_absence_since?(entry)
    from = entry.effective_on.to_date + 1
    timeline = @repository.employment_timeline(entry.person_id)
    return false if timeline.empty?
    return true if timeline.any? { |on, _| on.nil? }

    held = timeline.select { |on, _| on <= from }.max_by(&:first)
    return true unless held

    [ held, *timeline.select { |on, _| on > from } ].any? { |_, status| status != "employed" }
  end

  def absence_refusal(entry)
    "Someone this change took out of #{unit_name(unit_for(entry.unit_id))} isn't known to have been employed on every day since, " \
      "so the retirement can't be changed back"
  end

  # The ends a retirement made whose holders weren't employed on every day
  # since. The unit comes back without them, and their memberships stay ended.
  # The page's note and the write both read them here.
  #
  # @return [Array<OrgUnitActivity>]
  def left_out_ends(entries, retirements)
    entries.select do |entry|
      entry.event_type == "MembershipEnded" && retirements.any? { entry.causation_id == it.event_id } && absence_since?(entry)
    end
  end

  # The left-out ends, with every other part of the change that would put their
  # holder back on that unit: new terms, a move in, an owner removed.
  # Each stays as it is and settles with the retirement.
  def left_out_parts(entries, retirements)
    ends = left_out_ends(entries, retirements)
    ends + entries.select do |entry|
      ends.exclude?(entry) && LEFT_OUT_WITH_END.include?(entry.event_type) &&
        ends.any? { it.person_id == entry.person_id && [ entry.unit_id, entry.other_unit_id ].include?(it.unit_id) }
    end
  end


  def retired_with?(entry, retirement)
    return true if entry == retirement
    return false unless entry.unit_id == retirement.unit_id

    entry.event_type == "MembershipEnded" || (entry.event_type == "MembershipEndMoved" && capped_by(entry) == retirement.event_id) ||
      (entry.subject == "structure" && espalia?(retirement) && entry.event_id == withdrawal_of(retirement)&.event_id)
  end

  def espalia?(entry) = (entry.provider || ESPALIA) == ESPALIA

  # A retirement ends each membership as its holder, whoever supplies the unit
  # ([#1246](https://github.com/espaliahq/espalia/issues/1246)). Once Espalia
  # supplies it the HRIS can't place them again, so Espalia restores the ends
  # the retirement itself wrote; any other end stays the HRIS's to change.
  def retirement_end_espalia_restores?(entry, retirements)
    entry.event_type == "MembershipEnded" && retirements.any? { retired_with?(entry, it) } && unit_for(entry.unit_id)&.provider == ESPALIA
  end

  # A member an HRIS supplies comes back only through it. Anyone who sees the unit's activity reads the refusal,
  # so it names only someone still employed.
  def supplied_elsewhere(entry, in_retirement)
    return "#{HrisConfig.provider_label(entry.provider)} supplies this; change it there" unless in_retirement && entry.person_id

    member = (name = entry.person&.name) && employed_now?(entry.person_id) ? "#{name}'s" : "a former member's"
    "#{HrisConfig.provider_label(entry.provider)} supplies #{member} membership; change it there"
  end

  def employed_now?(person_id)
    timeline = @repository.employment_timeline(person_id)
    return true if timeline.empty?
    return false if timeline.any? { |on, _| on.nil? }

    today = ActsAsTenant.current_tenant.today
    timeline.select { |on, _| on <= today }.max_by(&:first)&.last == "employed"
  end

  def withdrawal_of(retirement)
    @withdrawals ||= {}
    return @withdrawals[retirement.event_id] if @withdrawals.key?(retirement.event_id)

    @withdrawals[retirement.event_id] = recorded_withdrawal(retirement)
  end

  # A retirement written before retirements named their structure can't tell its own withdrawal from one
  # made apart from it just before, even under one request on one date, so changing it back is refused.
  def recorded_withdrawal(retirement)
    events = Rails.configuration.event_store.read
    recorded = events.event(retirement.event_id).data
    return recorded[:withdrawal_id] && events.event(recorded[:withdrawal_id]) if recorded.key?(:withdrawal_id)

    previous = events.stream(EventStreamNaming.org_structure_stream).backward.from(retirement.event_id).limit(1).first
    return unless previous.is_a?(OrgGraph::Events::TaxonomyDefined) && previous.data[:levels].empty? &&
                  previous.data[:structure_unit_id] == retirement.unit_id

    raise "#{unit_name(unit_for(retirement.unit_id))}'s structure can't be matched to its retirement, so the retirement can't be changed back"
  end

  # A unit's own structure changes back whole: its declaration or withdrawal
  # with every unit it retyped, as one change.
  def ensure_structure_reversible!(structure, entries, apart_from:)
    raise whole_structure_refusal(structure.cause_id) unless apart_from
    unless entries.all? { it == structure || it.event_type == "UnitKindChanged" }
      raise "This came with a change to a unit's own structure, which can't be changed back yet"
    end
    carried = structure_kinds(structure, entries)
    stray = entries.find { it != structure && carried.exclude?(it) }
    ensure_kind_carried!(stray, structure) if stray
    moved_out = moved_out_refusal(structure, entries)
    raise moved_out if moved_out
    crossed = crossed_by_held_move(structure)
    raise crossed if crossed
    return unless structure.before && structure.after

    raise "A change to a structure's unit types can't be changed back yet"
  end

  # A move or a creation held across the change was written after it, so it comes back first, as every later change does.
  def crossed_by_held_move(structure)
    kinds = OrgUnitActivity.where(event_type: "UnitKindChanged", effective_on: structure.effective_on, changed_back_by_id: nil)
                           .order(:position).to_a.uniq(&:event_id).map { [ it, recorded(it).data ] }
    held = kinds.filter_map do |kind, data|
      next unless data[:move_id]
      next unless Rails.configuration.event_store.read.event(data[:move_id]).data[:structure_joined_id] == structure.unit_id

      [ kind, data[:move_id] ]
    end
    created = kinds.select { |_, data| data[:created_id] && created_across?(data[:created_id], structure.unit_id) }
    owner = unit_name(unit_for(structure.unit_id))
    if held.any?
      names = held.map { |kind, _| unit_name(unit_for(kind.unit_id)) }.uniq.sort.to_sentence
      moves = held.map(&:last).uniq.one? ? "that move" : "those moves"
      "#{names} moved into #{owner}'s structure across this change, so change #{moves} back first"
    elsif created.any?
      names = created.map { |kind, _| unit_name(unit_for(kind.unit_id)) }.uniq.sort.to_sentence
      verb = created.map { |kind, _| kind.unit_id }.uniq.one? ? "was" : "were"
      creations = created.map { |kind, _| kind.unit_id }.uniq.one? ? "that creation" : "those creations"
      "#{names} #{verb} created beneath #{owner}'s structure across this change, so change #{creations} back first"
    end
  end

  def held_creation?(creation) = recorded(creation).data[:structure_held_across_id].present?

  # Bringing it back would write its type changes without the held creation's checks.
  def unmade_held_creation?(entry)
    return false unless entry.changes_back_id

    changed = recorded_id(entry.changes_back_id).data
    changed[:created_id].present? || changed[:structure_held_across_id].present?
  end

  def created_kind?(entry) = entry.event_type == "UnitKindChanged" && recorded(entry).data[:created_id].present?

  # The type changes a creation held across a withdrawal wrote, which name it.
  def created_kinds(creation)
    OrgUnitActivity.where(cause_id: creation.cause_id, event_type: "UnitKindChanged").order(:position).to_a.uniq(&:event_id)
                   .select { recorded(it).data[:created_id] == creation.event_id }
  end

  # The structure the creation held across, and the one above it that day, which its change back needs the right to change.
  def creation_held(creation)
    held_id = recorded(creation).data[:structure_held_across_id]
    [ held_id, loaded_structure.structure_declared_above(held_id, creation.effective_on.to_s) ]
  end

  def trial_held_creation_back!(trial, creation)
    trial.change_held_creation_back(creation.unit_id, kinds: created_kinds(creation).map(&:event_id), changed_back_id: creation.event_id,
                                                      effective_on: creation.effective_on.to_s)
  end

  def created_across?(created_id, structure_unit_id)
    Rails.configuration.event_store.read.event(created_id).data[:structure_held_across_id] == structure_unit_id
  end

  # A type change the structure's conversion made, on a unit that has since left it, has nowhere to go back to.
  def ensure_kind_carried!(kind, structure)
    conversion = Rails.configuration.event_store.read.event(structure.event_id).data[:conversion].to_h.transform_keys(&:to_s)
    unless conversion[kind.before&.dig("level_id").to_s] == kind.after&.dig("level_id")
      raise "This came with a type change the structure's own change didn't make, which can't be changed back yet"
    end

    raise "#{unit_name(unit_for(kind.unit_id))} no longer sits beneath #{unit_name(unit_for(structure.unit_id))}"
  end

  # A move between structures changes back whole: the move with every unit
  # it retyped, as one change. A type change its conversion didn't make came
  # with it in the same request, and changing it back would need its own
  # inverse. A change back's conversion can be empty, as each unit took back
  # its own type, so its type changes count when they undo the reversed move's.
  def ensure_move_reversible!(move, entries, apart_from:)
    raise whole_refusal(move.cause_id, WHOLE_MOVE) unless apart_from

    conversion = Rails.configuration.event_store.read.event(move.event_id).data[:conversion].to_h.transform_keys(&:to_s)
    restored = restored_kind_ids(move)
    carried = lambda do |kind|
      kind.event_type == "UnitKindChanged" &&
        (conversion[kind.before&.dig("level_id").to_s] == kind.after&.dig("level_id") || restored.include?(kind.changes_back_id))
    end
    if entries.any? { it.event_type == "UnitKindChanged" && it.changes_back_id && recorded_id(it.changes_back_id).data[:move_id] }
      raise "This changed back a move held across a withdrawal, so move the unit again instead"
    end
    held = held_kinds(move).map(&:event_id)
    unless entries.all? { it.event_id == move.event_id || carried.(it) || held.include?(it.event_id) }
      raise "This came with a move between structures, which can't be changed back yet"
    end
    trial_held_move_back!(move) if held.any?
  end

  # Tries the write's own checks on a structure loaded for this alone; the trial is never stored.
  def trial_held_move_back!(move)
    trying do
      @repository.load_structure.change_held_move_back(move.unit_id, move.before["parent_id"], kinds: held_move_kinds(move),
                                                                                               changed_back_id: move.event_id,
                                                                                               effective_on: move.effective_on.to_s)
    end
  end

  # A trial's refusal is the write's; any other fault reads as not now on a preview.
  def trying
    yield
  rescue Refused
    raise
  rescue StandardError => e
    raise e.message if [ *OrgGraph::StructureAggregate::REFUSALS, OrgGraph::ProviderRefused ].include?(e.class)
    raise if !@previewing || e.is_a?(ActiveRecord::ActiveRecordError) || e.is_a?(ProjectionVersion::Rebuilding)

    Rails.error.report(e, handled: true)
    raise NOT_NOW
  end

  def restored_kind_ids(move)
    return [] unless move.changes_back_id

    reversed = OrgUnitActivity.find_by(event_id: move.changes_back_id)
    reversed ? OrgUnitActivity.where(cause_id: reversed.cause_id, event_type: "UnitKindChanged").pluck(:event_id) : []
  end

  # Sends the caller to the whole change, unless that is refused too.
  def whole_structure_refusal(cause_id) = whole_refusal(cause_id, WHOLE_STRUCTURE)

  def whole_refusal(cause_id, refusal) = cause_refusal(cause_id) || refusal

  # Without the type change the unit would hold a type its rules didn't on those days.
  def created_with_refusal(entry)
    "This came with creating #{unit_name(unit_for(entry.unit_id))} across a withdrawal, so change that creation back instead"
  end

  # A set dated before the membership it changed gave that membership an
  # earlier start. No command withdraws those days
  # ([#154](https://github.com/espaliahq/espalia/issues/154)), so its inverse
  # would only set the same terms on the same day again.
  def moved_start_earlier?(entry)
    entry.event_type == "MembershipSet" && entry.before && terms_known_before(entry).nil?
  end

  # A declaration is withdrawn, and a withdrawal declared again with the same
  # type ids; either way each unit goes back to the type its own entry says it
  # held, which inverting the conversion can't tell once two types became one.
  def undo_structure(entry, options, entries)
    kinds = kind_restores(entries)
    return @structure.change_declaration_back(entry.unit_id, kinds:, **options) if entry.after

    levels = Rails.configuration.event_store.read.event(entry.event_id).data[:previous_levels]
    @structure.change_withdrawal_back(entry.unit_id, levels:, kinds:, **options)
  end

  # The unit comes back, with any structure it withdrew, before its members
  # do. Each end it held back lifts first, so the unit's return says how many
  # stayed where they were, and settles the caps of its own that did, and
  # those a later leaving correction replaced.
  def undo_retirement(entry, options, entries, left_out)
    left_out_ids = left_out.map(&:person_id).uniq
    caps = caps_of([ entry ])
    people = caps.map(&:person_id).uniq
    latest = people.flat_map { @repository.load_person(it).latest_caps(entry.unit_id, capped_by_id: entry.event_id) }
    kept = people.flat_map { @people.lift_membership_caps(it, entry.unit_id, capped_by_id: entry.event_id) }
    own, superseded = caps.select { it.cause_id == entry.cause_id }.partition { latest.include?(it.event_id) }
    kept_cap_ids = own.map(&:event_id) & kept
    @structure.change_retirement_back(entry.unit_id, **structure_back(entry, entries), **options,
                                      ends_kept: kept.size, kept_cap_ids:, superseded_cap_ids: superseded.map(&:event_id),
                                      left_out_ids:, left_out_end_ids: left_out.map(&:event_id), returned_none: returns_none?(entry, entries, left_out_ids))
    kept.size
  end

  def retirements(entries, unit_id = nil)
    entries.select { it.event_type == "UnitRetired" && (unit_id.nil? || it.unit_id == unit_id) }
  end

  def returns_none?(retirement, entries, left_out_ids)
    left_out_ids.any? && caps_of([ retirement ]).empty? &&
      entries.none? { it.event_type == "MembershipEnded" && retired_with?(it, retirement) && left_out_ids.exclude?(it.person_id) } &&
      entries.none? { moves_back_into?(it, retirement.unit_id) && left_out_ids.exclude?(it.person_id) }
  end

  def moves_back_into?(entry, unit_id)
    return false unless entry.event_type == "MembershipMoved"

    (entry.after ? entry.other_unit_id : entry.unit_id) == unit_id
  end

  # A structure the retirement withdrew comes back over the units retired with it, as they come back too.
  def structure_back(retirement, entries)
    withdrawal = withdrawal_of(retirement) or return {}
    returning = entries.select { it.event_type == "UnitRetired" && it != retirement }.map(&:unit_id)
    { levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id, returning: }
  end

  def kind_restores(entries)
    entries.select { it.event_type == "UnitKindChanged" }.to_h do |kind|
      [ kind.unit_id, { level_id: kind.before["level_id"], changed_back_id: kind.event_id } ]
    end
  end

  # Each unit that moved goes back to the type its own entry says it held.
  def undo_move_across(entry, options, entries)
    return undo_held_move(entry, options) if held_kinds(entry).any?

    kinds = entries.select { it.event_type == "UnitKindChanged" }.to_h do |kind|
      [ kind.unit_id, { level_id: kind.before["level_id"], changed_back_id: kind.event_id } ]
    end
    @structure.change_move_back(entry.unit_id, entry.before["parent_id"], kinds:, **options)
  end

  def undo_held_move(entry, options)
    raise "A move held across a withdrawal changes back on its own date" unless options[:effective_on] == entry.effective_on.to_s

    @structure.change_held_move_back(entry.unit_id, entry.before["parent_id"], held: held_structures(entry),
                                                                               kinds: held_move_kinds(entry), **options)
  end

  def undo_held_creation(entry)
    @structure.change_held_creation_back(entry.unit_id, kinds: created_kinds(entry).map(&:event_id),
                                                        changed_back_id: entry.event_id, effective_on: entry.effective_on.to_s)
  end

  def undo_unit_created(entry, options, entries, named:, apart_from:)
    on = named ? options[:effective_on] : creation_retired_on(entry, entries, apart_from:).to_s
    @structure.retire_unit(entry.unit_id, **options, effective_on: on)
  end

  def undo_membership_set(entry, options)
    return @people.end_membership(entry.person_id, entry.unit_id, provider: ESPALIA, **options) unless entry.before

    terms = terms_known_before(entry).symbolize_keys.slice(:allocation, :role)
    @people.set_membership(entry.person_id, entry.unit_id, **terms, provider: ESPALIA, **options)
  end

  # The terms in effect on the entry's day as the history knew them just before
  # it. The entry's `before` is the change learned before it, which a backdated
  # change sits ahead of. Every membership period is learned from the person's
  # stream, so its earlier events say exactly what was known; timestamps can tie.
  def terms_known_before(entry)
    earlier = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(entry.person_id))
                   .to(entry.event_id).map(&:event_id)
    periods = membership_periods(entry).in_effect_on(entry.effective_on).where(learned_by_event_id: earlier)
    periods.where(superseded_by_event_id: nil).or(periods.where.not(superseded_by_event_id: earlier)).pick(:value)
  end

  def membership_periods(entry)
    OrgFactPeriod.where(subject_type: OrgGraph::Projections::History::PERSON, subject_id: entry.person_id,
                        fact: "membership", key: entry.unit_id)
  end

  def undo_membership_ended(entry, options)
    terms = entry.before.to_h.symbolize_keys.slice(:allocation, :role)
    @people.set_membership(entry.person_id, entry.unit_id, **terms, provider: ESPALIA, **options)
  end

  def undo_membership_moved(entry, options)
    from, to = entry.after ? [ entry.other_unit_id, entry.unit_id ] : [ entry.unit_id, entry.other_unit_id ]
    @people.move_membership(entry.person_id, to, from, **options)
  end

  def undo_unit_renamed(entry, options)
    @structure.rename_unit(entry.unit_id, entry.before["name"], **options)
  end

  def undo_unit_moved(entry, options)
    @structure.move_unit(entry.unit_id, entry.before["parent_id"], **options)
  end

  def undo_unit_kind_changed(entry, options)
    @structure.change_unit_kind(entry.unit_id, entry.before["level_id"], **options)
  end

  def undo_unit_owner_added(entry, options)
    @structure.remove_unit_owner(entry.unit_id, entry.person_id, **options)
  end

  def undo_unit_owner_removed(entry, options)
    @structure.add_unit_owner(entry.unit_id, entry.person_id, **options)
  end
end
