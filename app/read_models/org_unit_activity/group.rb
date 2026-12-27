# frozen_string_literal: true

# The entries of one unit's activity written under one cause, such as the
# moves, endings and succession of one approved split, read as one change.
#
# Built by {OrgUnitActivity.groups}. An entry alone in its cause is a group of one.
# It holds one unit's parts only; {OrgGraph::ChangeBackHandler#change_back_group}
# reverses the cause in every unit.
#
class OrgUnitActivity::Group
  MEMBERSHIP_PHRASES = {
    moved_in: "moved %s in", moved_out: "moved %s out", added: "added %s",
    changed: "changed the terms of %s", removed: "removed %s", end_moved: "moved the last day of %s"
  }.freeze
  private_constant :MEMBERSHIP_PHRASES

  # @return [Array<OrgUnitActivity>] newest first
  attr_reader :parts

  # @param parts [Array<OrgUnitActivity>] newest first, sharing one cause
  def initialize(parts)
    @parts = parts
  end

  # @return [String]
  def cause_id = latest.cause_id

  # @return [OrgUnitActivity]
  def latest = parts.first

  # @return [ActiveSupport::TimeWithZone]
  def learned_at = latest.learned_at

  # @return [String, nil]
  def plan_id = parts.filter_map(&:plan_id).first

  # @return [String, nil]
  def plan_change_id = parts.filter_map(&:plan_change_id).first

  # @return [Boolean] false once any part is in force again
  def changed_back? = parts.all?(&:changed_back?) && parts.none?(&:redone?)

  # What the group did, in a sentence: "split Payments into Billing and
  # Ledger", or "moved 10 people out and removed 2 people".
  #
  # @return [String]
  def summary
    succession = parts.find { |part| part.event_type == "UnitSucceeded" }&.then { succession_summary(it.after) }
    return [ handed_over_phrase, succession, *membership_phrases, *unit_phrases ].compact.to_sentence if handover

    succession || (membership_phrases + unit_phrases).to_sentence
  end

  private

  def succession_summary(after)
    names = unit_names(after.values_at("predecessor_ids", "successor_ids").flatten)
    predecessors, successors = after.values_at("predecessor_ids", "successor_ids").map do |ids|
      ids.map { |id| names.fetch(id, "an unnamed unit") }.sort.to_sentence
    end
    case [ after["predecessor_ids"].one?, after["successor_ids"].one? ]
    when [ true, true ] then "replaced #{predecessors} with #{successors}"
    when [ true, false ] then "split #{predecessors} into #{successors}"
    when [ false, true ] then "merged #{predecessors} into #{successors}"
    else "reorganised #{predecessors} into #{successors}"
    end
  end

  def unit_names(ids) = OrgUnit.where(id: ids).pluck(:id, :name).to_h

  def membership_phrases
    counts = parts.filter_map { |part| membership_change(part)&.then { [ it, part.person_id ] } }.uniq.map(&:first).tally
    MEMBERSHIP_PHRASES.filter_map do |change, phrase|
      count = counts[change] or next
      format(phrase, "#{count} #{'person'.pluralize(count)}")
    end
  end

  def membership_change(part)
    case part.event_type
    when "MembershipMoved" then part.after ? :moved_in : :moved_out
    when "MembershipSet" then membership_set_change(part)
    when "MembershipEnded" then :removed
    when "MembershipEndMoved" then :end_moved
    end
  end

  # A handover moves each member to the new provider on the same terms. That
  # is the handover itself, so it earns no phrase of its own.
  def membership_set_change(part)
    return :added unless part.before
    return if handover && part.before == part.after

    :changed
  end

  def handover = parts.find { |part| part.event_type == "UnitHandedOver" }

  def unit_phrases
    types = parts.map(&:event_type).tally
    [
      ("created the unit" if types["UnitCreated"]),
      renamed_phrase,
      ("moved the unit" if types["UnitMoved"]),
      ("changed its type" if types["UnitKindChanged"]),
      owners_phrase("added", types["UnitOwnerAdded"]),
      owners_phrase("removed", types["UnitOwnerRemoved"]),
      structure_phrase,
      retired_phrase,
      ("brought the unit back" if types["UnitReinstated"]),
      editors_phrase("made", types["OrgGraphEditorAdded"]),
      editors_phrase("removed", types["OrgGraphEditorRemoved"]),
      statuses_phrase("left", types["PersonLeft"]),
      statuses_phrase("returned", returns.count { !it.corrected_return? }.nonzero?),
      corrected_returns_phrase
    ].compact
  end

  # Only a creation's change back writes a retirement that changes something back.
  def retired_phrase
    retirement = parts.find { |part| part.event_type == "UnitRetired" } or return
    retirement.changes_back_id ? "changed back the unit's creation" : "retired the unit"
  end

  def structure_phrase
    change = parts.find { |part| part.event_type == "TaxonomyDefined" } or return
    return "gave it a structure of its own" unless change.before
    return "withdrew its structure" unless change.after

    "changed its structure's unit types"
  end

  def renamed_phrase
    renames = parts.select { |part| part.event_type == "UnitRenamed" }
    return if renames.empty?

    "renamed it from #{renames.last.before['name']} to #{renames.first.after['name']}"
  end

  def handed_over_phrase
    provider, field = handover.after.values_at("provider", "field")
    label = HrisConfig.provider_label(provider)
    return "handed it back to #{label}" if provider == OrgGraph::StructureAggregate::ESPALIA

    "handed it to #{label}, read from #{field}"
  end

  def editors_phrase(verb, count)
    "#{verb} #{count} Org Graph #{'editor'.pluralize(count)}" if count
  end

  def statuses_phrase(status, count)
    "marked #{count} #{'person'.pluralize(count)} as #{status}" if count
  end

  def returns = parts.select { it.event_type == "PersonReturned" }

  def corrected_returns_phrase
    count = returns.count(&:corrected_return?)
    "corrected #{count} #{'return'.pluralize(count)}" if count.positive?
  end

  def owners_phrase(verb, count)
    "#{verb} #{count} #{'owner'.pluralize(count)}" if count
  end
end
