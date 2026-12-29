# frozen_string_literal: true

# One unit's activity as the sidebar and its MCP read show it: a page of
# groups, newest first, each with its parts in words and the reason, if any,
# it can't be changed back by the person reading it. A unit's page also holds
# the reporting-line changes that changed who may change its structure, read
# from the Org Graph's history, which have no activity row and never change
# back. With no unit it reads the organisation's own activity, such as who was
# made an Org Graph editor.
#
# People are read through {Person}, so a forgotten person reads as
# {Person::FORMER_MEMBER}.
class OrgGraph::ActivityFeed
  PER_PAGE = 25

  # The last page a reader may ask for. A page reads every key above it, so
  # this bounds one request to 25,001 groups and as many reporting-line changes.
  MAX_PAGE = 1_000

  # Why nothing changes back for a reader who is neither an admin nor an editor.
  READER_REFUSAL = "Only a tenant admin or an Org Graph editor can change the Org Graph back."

  # An account given a grant before it was linked to a person.
  NO_PERSON = "an account with no person"

  # What a reader who may not change structures learns of a reporting-line change.
  LINE_SHORT = "Who may change this structure changed"

  LINE_REFUSAL = "%s supplies reporting lines. Change it there."
  LINE_SET_HERE = "This follows a reporting line. Change the reporting line itself."

  # Keeps a derived cause apart from every activity cause, so nothing changes it back.
  LINE_CAUSE = "reporting-line-"

  FORMER_OWNER = "a #{Person::FORMER_MEMBER.downcase}".freeze

  # Seconds the statements reading reporting-line changes may take together
  # before the page shows its groups without them.
  LINE_BUDGET = 2.0

  # Where a group or a reporting-line change sits in the merged list, before
  # anything is loaded to show it.
  CauseKey = Data.define(:cause_id, :learned_at)
  LineKey = Data.define(:cause_id, :learned_at, :changes)
  private_constant :LINE_REFUSAL, :LINE_CAUSE, :FORMER_OWNER, :CauseKey, :LineKey

  # A group of entries under one cause, as the person reading it may act on it.
  #
  # @!attribute group [OrgUnitActivity::Group]
  # @!attribute parts [Array<Part>] newest first
  # @!attribute refusal [String, nil] why the whole group can't be changed back
  # @!attribute unit_count [Integer] the units its cause touched, this one among them
  # @!attribute ends_kept [Integer] the ends its retirement held back that changing it back would leave
  # @!attribute left_out [Array<String>] the person ids changing it back would leave out, as
  #   {OrgGraph::ChangeBackHandler#left_out} reads them
  # @!attribute comes_back_empty [Boolean] whether changing it back would bring its unit back with none of
  #   the members it lost, as {OrgGraph::ChangeBackHandler#comes_back_empty?} reads it
  Item = Data.define(:group, :parts, :refusal, :unit_count, :ends_kept, :left_out, :comes_back_empty) do
    def initialize(left_out: [], comes_back_empty: false, **) = super

    # @return [Boolean]
    def comes_back_empty? = comes_back_empty

    # @return [Boolean]
    def changeable? = refusal.nil?

    # A unit's own structure changes back whole, even when it retyped no unit,
    # and so does a retirement, with the structure it withdrew and the
    # memberships it ended, and a change restored after its change back.
    #
    # @param parts [Array<Part>] the group's parts on this unit's page
    # @param unit_count [Integer] the units its cause touched
    # @return [Boolean]
    def self.whole_cause?(parts, unit_count)
      entry = parts.first.entry
      parts.many? || unit_count > 1 || entry.subject == "structure" || entry.event_type == "UnitRetired" || entry.redone?
    end

    # @return [Boolean] whether changing it back goes through its whole cause
    def whole_cause? = self.class.whole_cause?(parts, unit_count)

    # @return [String] the part itself when alone, so it names who it moved
    def headline = parts.one? ? parts.first.description : group.summary.upcase_first
  end

  # @!attribute entry [OrgUnitActivity, LineEntry]
  # @!attribute description [String] what it did, e.g. "Moved Ada Quill in from Checkout"
  # @!attribute by [String, nil] the person who made it, or the provider that
  #   supplied it; nil on a reporting-line change for a reader shown only that
  #   who may change the structure changed
  # @!attribute refusal [String, nil]
  # @!attribute end_kept [Boolean] whether it is an end a retirement held back
  #   that stayed when the retirement was changed back
  # @!attribute stayed_out [Boolean] whether it is a member's removal that the
  #   retirement's change back left in place, as they weren't here on every day
  #   since; only a reader who may change things back learns it
  # @!attribute left_in_place [Boolean] as stayed_out, for every reader: the
  #   removal still stands, though the change back marked it
  Part = Data.define(:entry, :description, :by, :refusal, :end_kept, :stayed_out, :left_in_place) do
    def initialize(end_kept: false, stayed_out: false, left_in_place: false, **) = super

    # @return [Boolean]
    def changeable? = refusal.nil?
  end

  # A reporting-line change in a part's place, with no activity row. A full
  # reader's id names the event; anyone else's is keyed and names none.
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

  # Whose last day a retirement's change back leaves, as a count.
  #
  # @param count [Integer]
  # @return [String] such as "2 last days"
  def self.last_days(count) = count == 1 ? "1 last day" : "#{count} last days"

  # The people a retirement's change back leaves out, by name; a forgotten
  # person reads as a former member.
  #
  # @param person_ids [Array<String>]
  # @return [String] e.g. "Ada Lovelace and a former member"
  def self.left_out(person_ids)
    names = Person.where(id: person_ids).pluck(:id, :name).to_h
    named = person_ids.filter_map { names[it] unless names[it].nil? || names[it] == Person::FORMER_MEMBER }
    former = person_ids.size - named.size
    named << (former == 1 ? "a former member" : "#{former} former members") if former.positive?
    named.to_sentence
  end

  # The note under a retirement's button, before it is changed back.
  #
  # @param item [Item]
  # @return [String, nil]
  def self.left_out_note(item)
    return if item.left_out.empty?

    who = "#{left_out(item.left_out)} will stay out, as they weren't here on every day since"
    item.comes_back_empty? ? "The unit will come back empty: #{who}." : "#{who.upcase_first}."
  end

  # Why a reporting-line change can't be changed back.
  #
  # @param provider [String] who supplies reporting lines now
  # @return [String]
  def self.line_refusal(provider)
    return LINE_SET_HERE if provider == OrgGraph::StructureAggregate::ESPALIA

    format(LINE_REFUSAL, HrisConfig.provider_label(provider))
  end

  attr_reader :unit, :page

  # @param unit [OrgUnit, nil] nil for the organisation's own activity
  # @param actor [AuthorizationContext] whose rights decide what can be changed back
  # @param page [Integer] from 1
  def initialize(unit:, actor:, page: 1)
    @unit = unit
    @page = page.to_i.clamp(1..)
    @actor = actor
    @change_back = OrgGraph::ChangeBackHandler.new(actor:)
    @change_back_allowed = OrgGraphPolicy.new(actor, :org_graph).edit_structure?
  end

  # @return [Boolean] whether the reader may change anything back at all
  def change_back? = @change_back_allowed

  # @return [Array<Item>] the page's groups and reporting-line changes, newest
  #   first, {PER_PAGE} of them together, less any group whose entries were
  #   gone by the time they were read
  def items
    read_page
    @items
  end

  # @return [Boolean] false on {MAX_PAGE}, which no reader may page past,
  #   and while the reporting-line changes can't be read, as no later page
  #   could be shown
  def next_page?
    read_page
    return false if page >= MAX_PAGE || lines_unavailable?

    organisation? ? organisation_keys.size > PER_PAGE : merged.size > page * PER_PAGE
  end

  # @return [Boolean] whether the reporting-line changes took too long to
  #   read, so page 1 holds only the unit's groups and a later page is
  #   {#page_unavailable?}
  def lines_unavailable?
    return false if organisation?

    read_page
    @lines_unavailable == true
  end

  # @return [Boolean] whether a page past the first can't be shown, as
  #   without the reporting-line changes it would be cut in the wrong place
  def page_unavailable? = page > 1 && lines_unavailable?

  # @return [Boolean] whether this is the organisation's own activity
  def organisation? = unit.nil?

  # Who marked a leaving or return with no person here: only an admin or an
  # editor may, and a marking stored before #1253 names neither membership.
  ADMIN_OR_EDITOR = "An admin or editor"

  # @param part [OrgUnitActivity]
  # @return [String] who made the change, as the leaving confirmations name a
  #   confirmer when they had no person here, or the provider that supplied it
  def self.by(part)
    return part.actor&.name || Person::FORMER_MEMBER if part.actor_id
    return by_account(part) if part.actor_as_platform_admin || part.actor_account_id
    return ADMIN_OR_EDITOR if part.status?

    HrisConfig.provider_label(part.provider || OrgGraph::StructureAggregate::ESPALIA)
  end

  # @param part [OrgUnitActivity] one whose actor had no person here
  # @return [String]
  def self.by_account(part)
    return HrisLeavingsConfirmation::PLATFORM_ADMIN if part.actor_as_platform_admin
    return Person::FORMER_MEMBER unless part.actor_account

    part.actor_account.person&.name || (part.status? ? ADMIN_OR_EDITOR : HrisLeavingsConfirmation::AN_ADMIN)
  end
  private_class_method :by_account

  private

  # Every key of a unit's feed down to the end of this page, and one more to
  # tell whether a next page follows.
  def depth = (page * PER_PAGE) + 1

  # The page's keys and the groups they name come from one snapshot, so a
  # rebuild committing between the reads can't change what the page shows.
  # Nothing from a snapshot that failed, even at commit, is kept, the change
  # back's own reads included, so a retry reads the whole page again.
  def read_page
    return if defined?(@items)

    @items = OrgUnitActivity.one_snapshot do
      organisation? ? organisation_keys : merged
      page > 1 && @lines_unavailable ? [] : page_items
    end
  rescue StandardError
    @merged = @organisation_keys = @lines_unavailable = @kind_names = nil
    @change_back = OrgGraph::ChangeBackHandler.new(actor: @actor)
    raise
  end

  # A group whose entries are gone by the time they're read is left out.
  def page_items
    lines = line_items(slice.grep(LineKey)).index_by { it.group.cause_id }
    loaded = groups(slice.grep(CauseKey))
    counts = unit_counts(loaded)
    loaded = loaded.index_by(&:cause_id)
    slice.filter_map { it.is_a?(LineKey) ? lines.fetch(it.cause_id) : loaded[it.cause_id]&.then { |group| item(group, counts) } }
  end

  def slice = organisation? ? organisation_keys.first(PER_PAGE) : merged[(page - 1) * PER_PAGE, PER_PAGE] || []

  # The organisation has no reporting-line changes to merge, so it reads
  # only its page and one more key to tell whether a next page follows.
  def organisation_keys
    @organisation_keys ||= keys(OrgUnitActivity.latest_causes(nil).offset((page - 1) * PER_PAGE).limit(PER_PAGE + 1))
  end

  # A unit's two lists, each newest first, merged by when each was learned.
  # On a tie the group comes first, so a unit with no reporting-line changes
  # pages exactly as its groups alone do.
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

  def cause_keys = keys(OrgUnitActivity.latest_causes(unit.id).limit(depth))

  def keys(causes)
    causes.pluck(:cause_id, Arel.sql("(ARRAY_AGG(learned_at ORDER BY position DESC))[1]"))
          .map { |cause_id, learned_at| CauseKey.new(cause_id:, learned_at:) }
  end

  def groups(keys)
    OrgUnitActivity.groups(unit&.id, keys.map(&:cause_id)).tap { preload(it) }
  end

  def unit_counts(groups)
    return {} if organisation? || groups.empty?

    OrgUnitActivity.where(cause_id: groups.map(&:cause_id)).group(:cause_id).distinct.count(:unit_id)
  end

  def preload(groups)
    ActiveRecord::Associations::Preloader.new(records: groups.flat_map(&:parts), associations: [ :person, :actor, :other_unit, { actor_account: :person } ]).call
  end

  def item(group, unit_counts)
    kept = kept_ends(group)
    stayed = stayed_out(group)
    parts = group.parts.map do |entry|
      end_kept = kept.include?(entry.event_id)
      left_in_place = stayed.include?(entry.event_id)
      stayed_out = left_in_place && change_back?
      description = describe(entry, end_kept:)
      description += ", who stayed out when the unit came back" if stayed_out
      Part.new(entry:, description:, by: self.class.by(entry), refusal: refusal(entry), end_kept:, stayed_out:, left_in_place:)
    end
    unit_count = unit_counts.fetch(group.cause_id, 1)
    whole = Item.whole_cause?(parts, unit_count)
    refusal = whole ? group_refusal(group.cause_id) : parts.first.refusal
    changeable = whole && refusal.nil?
    unit_id = @unit&.id || (group.parts.first.unit_id if unit_count == 1)
    left_out = left_out(group, changeable)
    Item.new(group:, parts:, refusal:, unit_count:, ends_kept: ends_kept(group, changeable), left_out:,
             comes_back_empty: left_out.any? && unit_id.present? && @change_back.comes_back_empty?(group.cause_id, unit_id))
  end

  # Everyone the whole cause leaves out, as the button changes it all back.
  def left_out(group, changeable)
    return [] unless changeable && !group.changed_back?

    @change_back.left_out(group.cause_id)
  end

  def ends_kept(group, changeable)
    return 0 unless changeable && !group.changed_back?

    @change_back.ends_kept(group.cause_id)
  end

  # The ends in the group a retirement held back that stayed when it was changed back, which that marks.
  def kept_ends(group)
    moved = group.parts.select { it.event_type == "MembershipEndMoved" && it.changed_back? }
    return Set.new if moved.empty?

    kept = OrgUnitActivity.where(event_id: moved.map(&:changed_back_by_id), event_type: "UnitReinstated")
                          .flat_map { it.after&.fetch("kept_cap_ids", nil) || [] }
    moved.map(&:event_id).to_set & kept
  end

  # The ends in the group of members a retirement's change back left out, which that settles.
  def stayed_out(group)
    ended = group.parts.select { it.event_type == "MembershipEnded" && it.changed_back? }
    return Set.new if ended.empty?

    left_out = OrgUnitActivity.where(event_id: ended.map(&:changed_back_by_id).uniq, event_type: "UnitReinstated")
                              .flat_map { it.after&.fetch("left_out_end_ids", nil) || [] }
    ended.map(&:event_id).to_set & left_out
  end

  def refusal(entry) = change_back? ? @change_back.refusal(entry) : READER_REFUSAL

  def group_refusal(cause_id) = change_back? ? @change_back.group_refusal(cause_id) : READER_REFUSAL

  def describe(entry, end_kept: false)
    person = entry.person&.name || (entry.person_id || !entry.grant? ? Person::FORMER_MEMBER : NO_PERSON)
    case entry.event_type
    when "MembershipSet" then entry.before ? "Changed #{person}'s terms" : "Added #{person}"
    when "MembershipEnded" then "Removed #{person}"
    when "MembershipEndMoved" then end_moved(entry, person, end_kept)
    when "MembershipMoved" then moved(entry, person)
    when "UnitCreated" then "Created the unit"
    when "UnitRenamed" then "Renamed it from #{entry.before['name']} to #{entry.after['name']}"
    when "UnitMoved" then "Moved the unit #{parent_phrase(entry.after['parent_id'])}"
    when "UnitKindChanged" then kind_change(entry.before["level_id"], entry.after["level_id"])
    when "UnitOwnerAdded" then "Made #{person} an owner"
    when "UnitOwnerRemoved" then "Removed #{person} as an owner"
    when "UnitRetired" then entry.changes_back_id ? "Changed back the unit's creation" : "Retired the unit"
    when "UnitReinstated" then reinstated(entry)
    when "TaxonomyDefined" then structure_change(entry)
    when "OrgGraphEditorAdded" then editor_added(entry, person)
    when "OrgGraphEditorRemoved" then "#{person} is no longer an Org Graph editor".upcase_first
    when "PersonLeft" then "Marked #{person} as left on #{entry.effective_on.strftime('%-d %b %Y')}"
    when "PersonReturned" then returned(entry, person)
    else OrgUnitActivity::Group.new([ entry ]).summary.upcase_first
    end
  end

  def returned(entry, person)
    on = entry.effective_on.strftime("%-d %b %Y")
    return "Marked #{person} as returned on #{on}" unless entry.corrected_return?

    from = entry.before&.dig("effective_on")&.then { " from #{Date.parse(it).strftime('%-d %b %Y')}" }
    "Corrected #{person}'s return#{from} to #{on}"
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

  def end_moved(entry, person, kept)
    moved = "Moved #{person}'s last day to #{entry.effective_on.strftime('%-d %b %Y')}"
    kept ? "#{moved}, where it stayed when the unit came back" : moved
  end

  def reinstated(entry)
    kept = entry.after&.fetch("ends_kept", nil)
    back = entry.after&.fetch("returned_none", nil) ? "Brought the unit back empty" : "Brought the unit back"
    back += left_out_clause(entry.after&.fetch("left_out_ids", nil)) || ""
    kept ? "#{back}, leaving #{self.class.last_days(kept)} where #{kept == 1 ? 'it was' : 'they were'}" : back
  end

  # Only a reader who may change things back learns who was away since; anyone else gets a count.
  def left_out_clause(person_ids)
    return if person_ids.blank?
    return " without #{person_ids.size == 1 ? 'one member' : "#{person_ids.size} members"}" unless change_back?

    " without #{self.class.left_out(person_ids)}, who #{person_ids.one? ? "wasn't" : "weren't"} here on every day since"
  end

  def moved(entry, person)
    other = entry.other_unit&.name || "another unit"
    entry.after ? "Moved #{person} in from #{other}" : "Moved #{person} out to #{other}"
  end

  # A full reader sees an entry per change. Any other reader sees one entry
  # for the changes in a row that took effect on the same day, so those merge
  # before the page is cut and a page holds what the reader sees. Only that
  # merge reads the change after a run, to tell whether the run has ended.
  def line_keys
    guarded do |before_statement|
      changes = OrgGraph::ReportingLineChanges.new(unit:, limit: depth, before_statement:).each.lazy
      runs = change_back? ? changes.map { [ it ] } : changes.chunk_while { |a, b| a.effective_on == b.effective_on }
      runs.first(depth).map { line_key(it) }
    end
  end

  # Bounds the read's SQL, not its wall-clock time. The deadline is checked
  # before each statement, which may run only for what is left of
  # {LINE_BUDGET}. Ruby work between statements and after the last one runs
  # on. Rolled back rather than released, so the timeout ends with it even
  # inside an outer transaction, and a cancelled read leaves that transaction
  # usable.
  def guarded
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LINE_BUDGET
    time_left = lambda do
      left = ((deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) * 1000).floor
      # A timeout of 0 would turn the timeout off.
      raise ActiveRecord::QueryCanceled, "reporting-line budget spent" unless left.positive?

      OrgFactPeriod.connection.execute(OrgFactPeriod.sanitize_sql_array([ "SET LOCAL statement_timeout = ?", left ]))
    end
    keys = nil
    OrgFactPeriod.transaction(requires_new: true) do
      keys = yield time_left
      raise ActiveRecord::Rollback
    end
    keys
  rescue ActiveRecord::QueryCanceled => e
    Rails.error.report(e, handled: true, context: { tenant_id: unit.tenant_id })
    @lines_unavailable = true
    []
  end

  def line_key(changes)
    LineKey.new(cause_id: change_back? ? full_cause(changes.first) : short_cause(changes), learned_at: changes.map(&:learned_at).max, changes:)
  end

  # Names the change by its event, and tells apart the people one event
  # changed without naming them: keyed, so a forgotten person's id can't be
  # matched against it.
  def full_cause(change) = "#{LINE_CAUSE}#{change.event_id}-#{line_digest("#{change.person_id}/#{change.effective_on}")}"

  # Keyed, so a reader shown only that something changed can't confirm an
  # event against it. It digests the run's oldest change, which separates two
  # runs on the same day and survives newer changes joining. Not a durable
  # handle: a backdated correction that drops that change gives a new one.
  def short_cause(changes) = "#{LINE_CAUSE}#{line_digest("#{unit.id}/#{changes.first.effective_on}/#{changes.last.event_id}")}"

  def line_digest(text)
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("org-graph-reporting-line"), text)[0, 16]
  end

  def line_items(keys) = change_back? ? full_line_items(keys) : keys.map { short_line_item(it) }

  # Forgotten owners a change reached share one part, so none is told apart.
  def full_line_items(keys)
    return [] if keys.empty?

    owners = Person.where(id: keys.flat_map { |key| key.changes.flat_map(&:owner_ids) }).index_by(&:id)
    refusal = self.class.line_refusal(OrgFactProvider.provider_for("manager"))
    keys.map do |key|
      change = key.changes.first
      by = HrisConfig.provider_label(change.provider || OrgGraph::StructureAggregate::ESPALIA)
      parts = key.changes.flat_map(&:owner_ids).uniq.map { |owner_id| [ owners[owner_id]&.then { it unless it.forgotten? }, owner_id ] }
                 .uniq { |owner, owner_id| reached_part(change, owner, owner_id) }
                 .map do |owner, owner_id|
        line_part(key, full_description(change, owner, owner_id), part: reached_part(change, owner, owner_id), owner:, by:, refusal:)
      end
      line_item(parts, refusal)
    end
  end

  def short_line_item(key)
    line_item([ line_part(key, LINE_SHORT, part: "short", owner: nil, by: nil, refusal: READER_REFUSAL) ], READER_REFUSAL)
  end

  # A forgotten owner is named only as a former member, never by id.
  def full_description(change, owner, owner_id)
    name = owner&.name || FORMER_OWNER
    line = change.person_id == owner_id ? "#{name}'s reporting line" : "the reporting line above #{name}"
    "#{line.upcase_first} changed, so who may change this structure changed"
  end

  def line_part(key, description, part:, owner:, by:, refusal:)
    entry = LineEntry.new(id: "#{key.cause_id}-#{part}", cause_id: key.cause_id, person_id: owner&.id, person: owner,
                          effective_on: key.changes.first.effective_on, learned_at: key.learned_at)
    Part.new(entry:, description:, by:, refusal:)
  end

  # A change that reached several owners has a part for each. Forgotten owners
  # share one, whose id names none of them; only one can be the person whose
  # own manager changed.
  def reached_part(change, owner, owner_id)
    return owner.id if owner

    change.person_id == owner_id ? "former-own" : "former"
  end

  def line_item(parts, refusal) = Item.new(group: LineGroup.new(parts.map(&:entry)), parts:, refusal:, unit_count: 1, ends_kept: 0)

  # Changing back a move held across a withdrawal can write a unit's type again on a day it already held it.
  def kind_change(before, after)
    before == after ? "Kept its type, #{kind_name(after)}" : "Changed its type from #{kind_name(before)} to #{kind_name(after)}"
  end

  def kind_name(level_id) = (@kind_names ||= OrgFactPeriod.kind_names).fetch(level_id, "a type since removed")

  def parent_phrase(parent_id)
    parent = parent_id && OrgUnit.find_by(id: parent_id)
    parent ? "under #{parent.name}" : "to the top"
  end
end
