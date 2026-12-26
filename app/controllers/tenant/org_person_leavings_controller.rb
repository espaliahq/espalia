# frozen_string_literal: true

# Marks someone as left, or back, from the person drawer ([#700](https://github.com/espaliahq/espalia/issues/700)), through the
# same operations as MCP. Each takes its own date, so the drawer's date for
# team changes doesn't move a leaving.
class Tenant::OrgPersonLeavingsController < ApplicationController
  include OrgPersonDrawer

  # POST /tenant/org_graph/people/:org_person_id/leaving
  def create
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { left_notice(marked) }) do
      Operations::OrgGraph::RecordLeaving.call(context: pundit_user, params: dated(:left_on))
    end
  end

  # DELETE /tenant/org_graph/people/:org_person_id/leaving
  def destroy
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { "Marked #{@person.name} as returned on #{day(marked[:effective_on])}." }, status: :see_other) do
      Operations::OrgGraph::RecordReturn.call(context: pundit_user, params: dated(:returned_on))
    end
  end

  private

  def left_notice(marked)
    return "Marked #{@person.name} as left on #{day(marked[:effective_on])}." if marked[:changed]

    "#{@person.name} was already marked as left on #{day(marked[:effective_on])}; nothing changed."
  end
end
