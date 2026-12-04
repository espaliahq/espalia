# frozen_string_literal: true

# Marks someone Espalia holds as back after a leaving ([#700](https://github.com/espaliahq/espalia/issues/700)), for an admin or
# Org Graph editor: the undo of {Operations::OrgGraph::RecordLeaving}.
class Operations::OrgGraph::RecordReturn < Operations::Base
  include Operations::OrgGraph::UnitWrite

  description "Mark someone who left as having returned, on effective_on (today by default), which can't be " \
              "before the day they left or after today. Only for someone whose employment status Espalia " \
              "holds. A return on their leaving date is recorded for the next day, when the leaving took " \
              "effect, so it undoes the leaving; effective_on in the result is the date recorded. Their " \
              "access comes back; their units and cycles don't. Refused for someone who hasn't left or has " \
              "been forgotten. Admins and Org Graph editors only, and only an admin for someone with admin access."
  approval :mcp_client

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
    marked = refusing_as_parameter_errors { person_handler.mark_returned(person_id, effective_on: on) }
    { person_id:, status: "returned", effective_on: marked.on&.iso8601, changed: marked.changed }
  end
end
