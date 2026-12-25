# frozen_string_literal: true

# Moves the return of someone Espalia holds as back at work
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)), for an admin or
# Org Graph editor. The start date follows in the same write.
class Operations::OrgGraph::CorrectReturn < Operations::Base
  include Operations::OrgGraph::UnitWrite
  include Operations::OrgGraph::DateParameter

  description "Correct the return date of someone who left and came back, to effective_on (today by default). " \
              "Only for someone whose employment status Espalia holds. Refused when the date is after today, " \
              "or before the leaving the return followed; a date on that leaving is recorded for the next day, " \
              "when the leaving took effect, and effective_on in the result is the date recorded. Also refused " \
              "when a fact recorded under the current return would fall in their time away, naming the fact " \
              "and its day. A start date after the leaving moves to the new return, and started_on in the result " \
              "says so; otherwise started_on is null. Refused for someone who " \
              "hasn't returned, for yourself, and for someone forgotten. current_returned_on is the return date " \
              "you read from org_graph_person_get's held_dates; refused, naming the return now held, when it " \
              "has changed since, so read it again. Admins and Org Graph editors only, and only an admin for " \
              "someone with admin access."
  approval :in_app

  parameter :person_id, String, required: true
  parameter :current_returned_on, String, required: true, allow_blank: false, schema: DATE_SCHEMA

  # The base right is checked before the person is read, so a refusal says
  # nothing of whether the id names anyone.
  def policy_check
    authorize :org_graph, :edit_structure?
    person_handler.check_marking!(person_id!(:person_id))
  end

  # @return [Hash] `{ person_id, status, effective_on, changed, started_on }`, read back from the Org Graph after the write
  def perform
    person_id = person_id!(:person_id)
    on = Date.iso8601(effective_on)
    current = parse_date(:current_returned_on)
    marked = refusing_as_parameter_errors { person_handler.correct_return(person_id, effective_on: on, current:) }
    { person_id:, status: "returned", effective_on: marked.on&.iso8601, changed: marked.changed,
      started_on: marked.started_on&.iso8601 }
  end
end
