# frozen_string_literal: true

# Corrects the return of someone back at work from the person drawer
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)), through the same
# operation as MCP.
class Tenant::OrgPersonReturnsController < ApplicationController
  include OrgPersonDrawer

  # PATCH /tenant/org_graph/people/:org_person_id/return
  def update
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { notice(marked) }, status: :see_other) do
      Operations::OrgGraph::CorrectReturn.call(context: pundit_user, params: dated(:returned_on, required: true).merge(read_back(:current_returned_on)))
    end
  end

  private

  def notice(marked)
    if marked[:changed]
      moved = " Their start date moved with it, to #{day(marked[:started_on])}." if marked[:started_on]
      return "Moved #{@person.name}'s return to #{day(marked[:effective_on])}.#{moved}"
    end

    "#{@person.name}'s return was already #{day(marked[:effective_on])}; nothing changed."
  end
end
