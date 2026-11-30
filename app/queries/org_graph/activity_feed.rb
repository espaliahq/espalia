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

  # Why a reporting-line change can't be changed back.
  #
  # @param provider [String] who supplies reporting lines now
  # @return [String]
  def self.line_refusal(provider)
    return LINE_SET_HERE if provider == OrgGraph::StructureAggregate::ESPALIA

    format(LINE_REFUSAL, HrisConfig.provider_label(provider))
  end

  LINE_REFUSAL = "%s supplies reporting lines. Change it there."
  LINE_SET_HERE = "This follows a reporting line. Change the reporting line itself."

  # Keeps a derived cause apart from every activity cause, so nothing changes it back.
  LINE_CAUSE = "reporting-line-"

  # A reporting-line change in a part's place. It has no activity row, so its
  # id names the event that recorded the change and the owner it reached.
  #
  # @!attribute person [Person, nil] the owner whose line changed, nil when
  #   forgotten or for a reader shown the short entry
  LineEntry = Data.define(:id, :cause_id, :person_id, :person, :effective_on, :learned_at) do
    # @return [String]
    def event_type = "ReportingLineChanged"

    # @return [nil] it changed no fact of the unit
    def subject = nil

    # @return [Boolean] always false: nothing changes it back
    def changed_back? = false

    # @return [nil]
    def plan_id = nil

    # @return [nil]
    def plan_change_id = nil
  end

  # A reporting-line change in a group's place.
  class LineGroup < OrgUnitActivity::Group
    # @return [String]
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

  # @return [Array<Item>] the page's groups and reporting-line changes, newest
  #   first, {PER_PAGE} of them together
  def items
    @items ||= begin
      lines = line_items(slice.grep(LineKey)).index_by { it.group.cause_id }
      loaded = groups(slice.grep(CauseKey)).index_by(&:cause_id)
      slice.map { it.is_a?(LineKey) ? lines.fetch(it.cause_id) : item(loaded.fetch(it.cause_id)) }
    end
  end

  # @return [Boolean]
  def next_page? = merged.size > page * PER_PAGE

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

  # Where a group or a reporting-line change sits in the merged list, before
  # anything is loaded to show it.
  CauseKey = Data.define(:cause_id, :learned_at)
  LineKey = Data.define(:cause_id, :learned_at, :changes)
  private_constant :CauseKey, :LineKey

  # Every key down to the end of this page, and one more to tell whether a
  # next page follows.
  def depth = (page * PER_PAGE) + 1

  def slice = merged[(page - 1) * PER_PAGE, PER_PAGE] || []

  # The two lists, each newest first, merged by when each was learned. On a
  # tie the group comes first, so a unit with no reporting-line changes pages
  # exactly as its groups alone do.
  def merged
    @merged ||= begin
      causes = cause_keys
      lines = line_keys
      out = []
      until out.size == depth || (causes.empty? && lines.empty?)
        out << (lines.any? && (causes.empty? || lines.first.learned_at > causes.first.learned_at) ? lines.shift : causes.shift)
      end
      out
    end
  end

  def cause_keys
    OrgUnitActivity.latest_causes(unit&.id).limit(depth)
                   .pluck(:cause_id, Arel.sql("(ARRAY_AGG(learned_at ORDER BY position DESC))[1]"))
                   .map { |cause_id, learned_at| CauseKey.new(cause_id:, learned_at:) }
  end

  def groups(keys)
    OrgUnitActivity.groups(unit&.id, keys.map(&:cause_id)).tap { preload(it) }.tap { @groups = it }
  end

  def unit_counts
    @unit_counts ||= OrgUnitActivity.where(cause_id: @groups.map(&:cause_id)).group(:cause_id).distinct.count(:unit_id)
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

  # A full reader sees a part per change; any other reader sees one entry
  # for the changes learned together with the same date, so those merge
  # before the page is cut and a page holds what the reader sees.
  def line_keys
    return [] if organisation?

    key = change_back? ? :event_id.to_proc : ->(change) { [ change.effective_on, change.learned_at ] }
    limit = depth
    loop do
      changes = OrgGraph::ReportingLineChanges.new(unit:, limit:).to_a
      grouped = changes.chunk_while { |a, b| key.(a) == key.(b) }.to_a
      return grouped.first(depth).map { line_key(it) } if grouped.size >= depth || changes.size < limit

      limit *= 2
    end
  end

  def line_key(changes) = LineKey.new(cause_id: "#{LINE_CAUSE}#{changes.first.event_id}", learned_at: changes.first.learned_at, changes:)

  def line_items(keys) = change_back? ? full_line_items(keys) : keys.map { short_line_item(it) }

  # Forgotten owners a change reached share one part, so none is told apart.
  def full_line_items(keys)
    return [] if keys.empty?

    owners = Person.where(id: keys.flat_map { it.changes.sole.owner_ids }).index_by(&:id)
    refusal = self.class.line_refusal(OrgFactProvider.provider_for("manager"))
    keys.map do |key|
      change = key.changes.sole
      parts = change.owner_ids.map { |owner_id| [ owners[owner_id]&.then { it unless it.forgotten? }, owner_id ] }
                    .uniq { |owner, owner_id| reached_part(change, owner, owner_id) }
                    .map do |owner, owner_id|
        by = HrisConfig.provider_label(change.provider || OrgGraph::StructureAggregate::ESPALIA)
        line_part(change, full_description(change, owner, owner_id), part: reached_part(change, owner, owner_id), owner:, by:, refusal:)
      end
      line_item(parts, refusal)
    end
  end

  def short_line_item(key)
    line_item([ line_part(key.changes.first, LINE_SHORT, part: "short", owner: nil, by: nil, refusal: READER_REFUSAL) ], READER_REFUSAL)
  end

  FORMER_OWNER = "a #{Person::FORMER_MEMBER.downcase}".freeze
  private_constant :FORMER_OWNER

  # A forgotten owner is named only as a former member, never by id.
  def full_description(change, owner, owner_id)
    name = owner&.name || FORMER_OWNER
    line = change.person_id == owner_id ? "#{name}'s reporting line" : "the reporting line above #{name}"
    "#{line.upcase_first} changed, so who may change this structure changed"
  end

  def line_part(change, description, part:, owner:, by:, refusal:)
    entry = LineEntry.new(id: "#{LINE_CAUSE}#{change.event_id}-#{part}", cause_id: "#{LINE_CAUSE}#{change.event_id}", person_id: owner&.id, person: owner,
                          effective_on: change.effective_on, learned_at: change.learned_at)
    Part.new(entry:, description:, by:, refusal:)
  end

  # A change that reached several owners has a part for each. Forgotten owners
  # share one, whose id names none of them; only one can be the person whose
  # own manager changed.
  def reached_part(change, owner, owner_id)
    return owner.id if owner

    change.person_id == owner_id ? "former-own" : "former"
  end

  def line_item(parts, refusal) = Item.new(group: LineGroup.new(parts.map(&:entry)), parts:, refusal:, unit_count: 1)

  def kind_name(level_id) = (@kind_names ||= OrgFactPeriod.kind_names).fetch(level_id, "a type since removed")

  def parent_phrase(parent_id)
    parent = parent_id && OrgUnit.find_by(id: parent_id)
    parent ? "under #{parent.name}" : "to the top"
  end
end
