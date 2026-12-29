# frozen_string_literal: true

# One unit's activity feed (#137), the read behind the Units view's sidebar,
# or with no unit the organisation's own: who was made an Org Graph editor,
# who stopped being one, and who someone marked as left or returned. The
# organisation's feed is for admins and editors. People are named through
# {Person}, so a forgotten person reads as a former member.
class Operations::OrgGraph::Activity < Operations::Base
  description "Read one Org Graph unit's activity, newest first, 25 entries a page. Leave out unit_id to " \
              "read the organisation's own activity instead: who was made an Org Graph editor, who " \
              "stopped being one, and who someone marked as left or returned. These can't be changed " \
              "back here. A group is every change made under one cause, such as one request or one " \
              "approved plan change. Each group has its summary, who made it (a person's name, or the provider that supplied it), " \
              "when it took effect, when the Org Graph learned it, any plan reference, its parts and " \
              "whether the caller can change it back, with the reason when not. Each part has its own " \
              "id, description and change-back answer. Changing a group back reverses it in every unit " \
              "it touched, and units_touched counts them. For a retirement, ends_kept_on_change_back counts the " \
              "last days, held back by it, that would stay where they are; one person can have several. left_out_on_change_back names " \
              "anyone it took out who wasn't here on every day since: they stay out, and their memberships stay ended. " \
              "It is null when no one would. Once it is changed back, a part with " \
              "end_kept true is such a last day: it reads as changed back, but the day it moved to stayed. " \
              "A part with stayed_out true is a removal it left in place: that person stayed out. " \
              "Only an admin or an Org Graph editor sees the flag; for everyone, such a removal's changed_back is false. " \
              "Only an admin or an Org Graph editor can change " \
              "anything back. A unit's activity is for anyone org_graph_units admits, whichever unit it is; " \
              "the organisation's is for admins and Org Graph editors. A unit's feed also shows when a " \
              "reporting line changed who may change its structure (event_type ReportingLineChanged), " \
              "read from the Org Graph's history as it stood that day and counted toward the page with " \
              "the groups; these never change back here. An admin or Org Graph editor sees which owner's " \
              "reporting line the change reached and who supplied it; anyone else sees only that who " \
              "may change this structure changed, and when, with no person or provider, one entry for " \
              "the changes in a row that took effect on the same day. When the reporting-line changes take " \
              "too long to read, reporting_lines_unavailable is true, page 1 holds only the unit's groups and " \
              "next_page is false. A later page can't be cut without them, so page_unavailable is true and it " \
              "holds no groups: read page 1, or try again shortly."
  category :read
  approval :none

  parameter :unit_id, String, required: false, allow_blank: false, schema: { format: "uuid" }
  parameter :page, Integer, required: false, schema: { maximum: ::OrgGraph::ActivityFeed::MAX_PAGE }

  def policy_check
    authorize :org_graph, params[:unit_id].nil? ? :edit_structure? : :show_units?
  end

  # @return [Hash] `:unit_id` (nil for the organisation), `:page`, `:next_page`,
  #   `:reporting_lines_unavailable`, `:page_unavailable` and `:groups`
  # @raise [Operations::Base::ParameterError] for a unit the Org Graph doesn't
  #   hold, or a page past {OrgGraph::ActivityFeed::MAX_PAGE}
  def perform
    feed = ::OrgGraph::ActivityFeed.new(unit:, actor: context, page:)

    { unit_id: feed.unit&.id, page: feed.page, next_page: feed.next_page?,
      reporting_lines_unavailable: feed.lines_unavailable?, page_unavailable: feed.page_unavailable?, groups: feed.items.map { group_payload(it) } }
  end

  private

  def page
    page = params[:page] || 1
    raise ParameterError, "page must be at most #{::OrgGraph::ActivityFeed::MAX_PAGE}" if page > ::OrgGraph::ActivityFeed::MAX_PAGE

    page
  end

  def unit
    return if params[:unit_id].nil?

    OrgUnit.find_by(id: params[:unit_id].to_s.downcase) or raise ParameterError, "unit_id names no unit in the Org Graph"
  end

  def group_payload(item)
    group = item.group
    {
      cause_id: group.cause_id,
      summary: item.headline,
      by: item.parts.first.by,
      effective_on: group.latest.effective_on&.iso8601,
      learned_at: group.learned_at.iso8601,
      plan_id: group.plan_id,
      plan_change_id: group.plan_change_id,
      changed_back: group.changed_back?,
      units_touched: item.unit_count,
      can_change_back: item.changeable?,
      cannot_change_back_because: item.refusal,
      ends_kept_on_change_back: item.ends_kept,
      left_out_on_change_back: OrgGraph::ActivityFeed.left_out_note(item),
      parts: item.parts.map { part_payload(it) }
    }
  end

  def part_payload(part)
    entry = part.entry
    {
      id: entry.id,
      event_type: entry.event_type,
      description: part.description,
      by: part.by,
      person_id: entry.person_id,
      person_name: entry.person_id && (entry.person&.name || Person::FORMER_MEMBER),
      effective_on: entry.effective_on&.iso8601,
      learned_at: entry.learned_at.iso8601,
      changed_back: entry.changed_back? && !entry.redone? && !part.left_in_place,
      end_kept: part.end_kept,
      stayed_out: part.stayed_out,
      can_change_back: part.changeable?,
      cannot_change_back_because: part.refusal
    }
  end
end
