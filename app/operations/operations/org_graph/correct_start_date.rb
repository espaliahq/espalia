# frozen_string_literal: true

# Corrects the start date of someone Espalia holds
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)), for an admin or
# Org Graph editor.
class Operations::OrgGraph::CorrectStartDate < Operations::Base
  include Operations::OrgGraph::UnitWrite
  include Operations::OrgGraph::DateParameter

  description "Correct the start date of someone whose employment status Espalia holds, to started_on. " \
              "Only for a hire yet to start, or someone at work who has never left: anyone who has left, or " \
              "is back on a return, is refused. Refused after today for someone who has started, and for someone " \
              "at work when a fact recorded under the current start would fall before the new one, naming the " \
              "fact and its day. " \
              "current_started_on is the start date you read from org_graph_person_get's held_dates, blank " \
              "for none; refused, naming the start now held, when it has changed since, so read it again. " \
              "Refused for yourself and for someone forgotten. Admins and Org Graph editors only, and only an admin for someone with admin access."
  approval :in_app

  parameters.delete(:effective_on)
  parameter :person_id, String, required: true
  parameter :started_on, String, required: true, allow_blank: false, schema: DATE_SCHEMA
  parameter :current_started_on, String, required: true, schema: DATE_OR_BLANK_SCHEMA

  # The base right is checked before the person is read, so a refusal says
  # nothing of whether the id names anyone.
  def policy_check
    authorize :org_graph, :edit_structure?
    person_handler.check_marking!(person_id!(:person_id))
  end

  # @return [Hash] `{ person_id, started_on, changed }`, read back from the Org Graph after the write
  def perform
    person_id = person_id!(:person_id)
    started_on = parse_date(:started_on)
    current = parse_date(:current_started_on)
    marked = refusing_as_parameter_errors { person_handler.correct_start_date(person_id, started_on:, current:) }
    { person_id:, started_on: marked.on&.iso8601, changed: marked.changed }
  end
end
