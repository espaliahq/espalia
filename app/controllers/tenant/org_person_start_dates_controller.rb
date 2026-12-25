# frozen_string_literal: true

# Corrects someone's start date from the person drawer
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)), through the same
# operation as MCP.
class Tenant::OrgPersonStartDatesController < ApplicationController
  include OrgPersonDrawer

  # PATCH /tenant/org_graph/people/:org_person_id/start_date
  def update
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { notice(marked) }, status: :see_other) do
      Operations::OrgGraph::CorrectStartDate.call(context: pundit_user, params: dated(:started_on, as: :started_on, required: true).merge(read_back(:current_started_on)))
    end
  end

  private

  def notice(marked)
    return "Changed #{@person.name}'s start date to #{day(marked[:started_on])}." if marked[:changed]

    "#{@person.name}'s start date was already #{day(marked[:started_on])}; nothing changed."
  end
end
