# frozen_string_literal: true

# One unit's activity as the sidebar and its MCP read show it: a page of
# groups, newest first, each with its parts in words and the reason, if any,
# it can't be changed back by the person reading it. With no unit it reads
# the organisation's own activity, such as who was made an Org Graph editor.
#
# People are read through {Person}, so a forgotten person reads as
# {Person::FORMER_MEMBER}.
class OrgGraph::ActivityFeed
  PER_PAGE = 25

  # Why nothing changes back for a reader who is neither an admin nor an editor.
  READER_REFUSAL = "Only a tenant admin or an Org Graph editor can change the Org Graph back."

  # A group of entries under one cause, as the person reading it may act on it.
  #
  # @!attribute group [OrgUnitActivity::Group]
  # @!attribute parts [Array<Part>] newest first
  # @!attribute refusal [String, nil] why the whole group can't be changed back
  # @!attribute unit_count [Integer] the units its cause touched, this one among them
  Item = Data.define(:group, :parts, :refusal, :unit_count) do
    # @return [Boolean]
    def changeable? = refusal.nil?

    # A unit's own structure changes back whole, even when it retyped no unit.
    def self.whole_cause?(parts, unit_count) = parts.many? || unit_count > 1 || parts.first.entry.subject == "structure"

    # @return [Boolean] whether changing it back goes through its whole cause
    def whole_cause? = self.class.whole_cause?(parts, unit_count)

    # @return [String] the part itself when alone, so it names who it moved
    def headline = parts.one? ? parts.first.description : group.summary.upcase_first
  end

  # @!attribute entry [OrgUnitActivity]
  # @!attribute description [String] what it did, e.g. "Moved Ada Quill in from Checkout"
  # @!attribute by [String] the person who made it, or the provider that supplied it
  # @!attribute refusal [String, nil]
  Part = Data.define(:entry, :description, :by, :refusal) do
    # @return [Boolean]
    def changeable? = refusal.nil?
  end

  # What a reader who may not change structures learns of a reporting-line change.
  LINE_SHORT = "Who may change this structure changed"

  # Why a reporting-line change can't be changed back, by who supplied it.
  def self.line_refusal(by) =
    by == HrisConfig.provider_label(OrgGraph::StructureAggregate::ESPALIA) ? LINE_SET_HERE : format(LINE_REFUSAL, by)

  LINE_REFUSAL = "%s supplies reporting lines. Change it there."
  LINE_SET_HERE = "This follows a reporting line. Change the reporting line itself."

  # Keeps a derived cause apart from every activity cause, so nothing changes it back.
  LINE_CAUSE = "reporting-line-"

  # A reporting-line change in a part's place. It has no activity row, so its
  # id names the history period it was read from.
  LineEntry = Data.define(:id, :cause_id, :person_id, :person, :effective_on, :learned_at) do
    def event_type = "ReportingLineChanged"

    def subject = nil

    def changed_back? = false

    def plan_id = nil

    def plan_change_id = nil
  end

  # A reporting-line change in a group's place.
  class LineGroup < OrgUnitActivity::Group
    def summary = "a reporting line changed"
  end

  attr_reader :unit, :page

  # @param unit [OrgUnit, nil] nil for the organisation's own activity
  # @param actor [AuthorizationContext] whose rights decide what can be changed back
  # @param page [Integer] from 1
  def initialize(unit:, actor:, page: 1)
    @unit = unit
    @page = page.to_i.clamp(1..)
    @change_back = OrgGraph::ChangeBackHandler.new(actor:)
    @change_back_allowed = OrgGraphPolicy.new(actor, :org_graph).edit_structure?
  end

  # @return [Boolean] whether the reader may change anything back at all
  def change_back? = @change_back_allowed

  # @return [Array<Item>] the page's groups, with the reporting-line changes
  #   learned in the same span merged in by when they were learned
  def items = @items ||= merge(groups.map { |group| item(group) }, line_items)

  # @return [Boolean]
  def next_page? = entries.distinct.count(:cause_id) > page * PER_PAGE

  # An account given a grant before it was linked to a person.
  NO_PERSON = "an account with no person"

  # @return [Boolean] whether this is the organisation's own activity
  def organisation? = unit.nil?

  # @param part [OrgUnitActivity]
  # @return [String] the person who made the change, or the provider that supplied it
  def self.by(part)
    return part.actor&.name || Person::FORMER_MEMBER if part.actor_id

    HrisConfig.provider_label(part.provider || OrgGraph::StructureAggregate::ESPALIA)
  end

  private

  def groups
    @groups ||= OrgUnitActivity.feed(unit&.id, page:, per_page: PER_PAGE).tap { preload(it) }
  end

  def entries = unit ? OrgUnitActivity.for_unit(unit.id) : OrgUnitActivity.for_organisation

  def unit_counts
    @unit_counts ||= OrgUnitActivity.where(cause_id: groups.map(&:cause_id)).group(:cause_id).distinct.count(:unit_id)
  end

  def preload(groups)
    ActiveRecord::Associations::Preloader.new(records: groups.flat_map(&:parts), associations: %i[person actor other_unit]).call
  end

  def item(group)
    parts = group.parts.map do |entry|
      Part.new(entry:, description: describe(entry), by: self.class.by(entry), refusal: refusal(entry))
    end
    unit_count = organisation? ? 1 : unit_counts.fetch(group.cause_id, 1)
    refusal = Item.whole_cause?(parts, unit_count) ? group_refusal(group.cause_id) : parts.first.refusal
    Item.new(group:, parts:, refusal:, unit_count:)
  end

  def refusal(entry) = change_back? ? @change_back.refusal(entry) : READER_REFUSAL

  def group_refusal(cause_id) = change_back? ? @change_back.group_refusal(cause_id) : READER_REFUSAL

  def describe(entry)
    person = entry.person&.name || (entry.person_id || !entry.grant? ? Person::FORMER_MEMBER : NO_PERSON)
    case entry.event_type
    when "MembershipSet" then entry.before ? "Changed #{person}'s terms" : "Added #{person}"
    when "MembershipEnded" then "Removed #{person}"
    when "MembershipMoved" then moved(entry, person)
    when "UnitCreated" then "Created the unit"
    when "UnitRenamed" then "Renamed it from #{entry.before['name']} to #{entry.after['name']}"
    when "UnitMoved" then "Moved the unit #{parent_phrase(entry.after['parent_id'])}"
    when "UnitKindChanged" then "Changed its type from #{kind_name(entry.before['level_id'])} to #{kind_name(entry.after['level_id'])}"
    when "UnitOwnerAdded" then "Made #{person} an owner"
    when "UnitOwnerRemoved" then "Removed #{person} as an owner"
    when "UnitRetired" then "Retired the unit"
    when "TaxonomyDefined" then structure_change(entry)
    when "OrgGraphEditorAdded" then editor_added(entry, person)
    when "OrgGraphEditorRemoved" then "#{person} is no longer an Org Graph editor".upcase_first
    else OrgUnitActivity::Group.new([ entry ]).summary.upcase_first
    end
  end

  def editor_added(entry, person)
    return "Made #{person} an Org Graph editor" unless entry.after["already_held"]

    "#{person} was already an Org Graph editor on #{entry.effective_on.strftime('%-d %b %Y')}".upcase_first
  end

  def structure_change(entry)
    before, after = [ entry.before, entry.after ].map { it&.fetch("types")&.to_sentence }
    return "Gave it a structure of its own: #{after}" unless before
    return "Withdrew its structure of #{before}" unless after

    "Changed its structure's unit types from #{before} to #{after}"
  end

  def moved(entry, person)
    other = entry.other_unit&.name || "another unit"
    entry.after ? "Moved #{person} in from #{other}" : "Moved #{person} out to #{other}"
  end

  # ── Reporting-line changes ([#537](https://github.com/espaliahq/espalia/issues/537)) ──
  #
  # Derived from the Org Graph's history when the feed is read, so they have
  # no activity row and nothing changes them back. A reader who may change
  # structures sees whose line changed and who supplied it; any other reader
  # learns only that who may change this structure changed, and when.

  def line_items
    return [] if organisation? || (page > 1 && groups.empty?)

    changes = OrgGraph::ReportingLineChanges.new(unit:, after: (oldest(groups) if next_page?), through: newer_page_floor).to_a
    change_back? ? full_line_items(changes) : short_line_items(changes)
  end

  # The oldest group the newer page shows, which bounds this page's span.
  def newer_page_floor
    return if page == 1

    oldest(OrgUnitActivity.feed(unit.id, page: page - 1, per_page: PER_PAGE))
  end

  def oldest(groups) = groups.map(&:learned_at).min

  def full_line_items(changes)
    owners = Person.where(id: changes.map(&:owner_id)).index_by(&:id)
    changes.group_by(&:id).map do |_, reached|
      parts = reached.map do |change|
        owner = owners[change.owner_id]
        owner = nil if owner&.forgotten?
        by = HrisConfig.provider_label(change.provider || OrgGraph::StructureAggregate::ESPALIA)
        line_part(change, full_description(change, owner), owner:, by:, refusal: self.class.line_refusal(by))
      end
      line_item(parts, parts.first.refusal)
    end
  end

  def short_line_items(changes)
    changes.group_by { [ it.effective_on, it.learned_at ] }.map do |_, same_day|
      line_item([ line_part(same_day.first, LINE_SHORT, owner: nil, by: nil, refusal: READER_REFUSAL) ], READER_REFUSAL)
    end
  end

  # A forgotten owner is named only as a former member, never by id.
  def full_description(change, owner)
    whose = owner ? "#{owner.name}'s" : "a former member's"
    line = change.person_id == change.owner_id ? "#{whose} reporting line" : "the reporting line above #{owner&.name || 'a former member'}"
    "#{line.upcase_first} changed, so who may change this structure changed"
  end

  def line_part(change, description, owner:, by:, refusal:)
    entry = LineEntry.new(id: owner_part_id(change, owner), cause_id: "#{LINE_CAUSE}#{change.event_id}", person_id: owner&.id, person: owner,
                          effective_on: change.effective_on, learned_at: change.learned_at)
    Part.new(entry:, description:, by:, refusal:)
  end

  # A change that reached several owners has a part for each.
  def owner_part_id(change, owner) = owner ? "#{change.id}-#{owner.id}" : change.id

  def line_item(parts, refusal) = Item.new(group: LineGroup.new(parts.map(&:entry)), parts:, refusal:, unit_count: 1)

  # Keeps the groups' own order and places each change before the first
  # group learned earlier than it.
  def merge(items, line_items)
    line_items.sort_by { -it.group.learned_at.to_f }.each_with_object(items.dup) do |line, merged|
      at = merged.index { !it.group.is_a?(LineGroup) && it.group.learned_at < line.group.learned_at } || merged.size
      merged.insert(at, line)
    end
  end

  def kind_name(level_id) = (@kind_names ||= OrgFactPeriod.kind_names).fetch(level_id, "a type since removed")

  def parent_phrase(parent_id)
    parent = parent_id && OrgUnit.find_by(id: parent_id)
    parent ? "under #{parent.name}" : "to the top"
  end
end
