# frozen_string_literal: true

# Marks someone whose employment status Espalia holds as having left ([#700](https://github.com/espaliahq/espalia/issues/700)),
# for an admin or Org Graph editor. It writes the same leaving a sync does,
# so their access ends at once and they leave their units and cycles.
class Operations::OrgGraph::RecordLeaving < Operations::Base
  include Operations::OrgGraph::UnitWrite

  description "Mark someone as having left the organisation, on effective_on (today by default). Only for " \
              "someone whose employment status Espalia holds; an HRIS supplies everyone else's. Their access " \
              "ends at once and they leave their units and cycles. They are forgotten once the retention " \
              "period after their leaving date passes. Marking them as returned gives back their access, but " \
              "not their units or cycles. Marking them again with another date corrects the date and moves the " \
              "ends of the memberships the leaving ended, never before a membership's last change or past its " \
              "unit's retirement; an end someone set or changed by hand stays. Refused for yourself and for the " \
              "organisation's last admin. Also refused for a date after today, before they started, more than " \
              "one day before their latest return, before the leaving that return followed, before the leaving " \
              "a return this leaving replaced had followed while a membership that leaving ended has changed " \
              "since, or so early they would be forgotten at once; each " \
              "refusal names the date to retry with. When that earliest date is after today, no new or changed date " \
              "is accepted yet, and the refusal names the day from which one is. Marking them again on the " \
              "leaving date held changes nothing and is never refused for its date. Admins and Org " \
              "Graph editors only, and only an admin for someone with admin access."
  approval :in_app

  parameter :person_id, String, required: true

  # The base right is checked before the person is read, so a refusal says
  # nothing of whether the id names anyone.
  def policy_check
    authorize :org_graph, :edit_structure?
    person_handler.check_marking!(person_id!(:person_id))
  end

  # @return [Hash] `{ person_id, status, effective_on, changed }`, read back from the Org Graph after the write
  def perform
    person_id = person_id!(:person_id)
    on = Date.iso8601(effective_on)
    marked = refusing_as_parameter_errors { person_handler.mark_left(person_id, effective_on: on) }
    held = { person_id:, status: "left", effective_on: marked.on&.iso8601, changed: marked.changed }
    marked.changed ? held : held.merge(note: "Already marked as left on #{held[:effective_on]}; nothing changed")
  end
end
