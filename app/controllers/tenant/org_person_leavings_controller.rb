# frozen_string_literal: true

# Marks someone as left, or back, from the person drawer ([#700](https://github.com/espaliahq/espalia/issues/700)), through the
# same operations as MCP. Each takes its own date, so the drawer's date for
# team changes doesn't move a leaving. The leaving page
# ([#1118](https://github.com/espaliahq/espalia/issues/1118)) marks someone as left
# without the units, so it opens while a structure rebuild holds the drawer.
class Tenant::OrgPersonLeavingsController < ApplicationController
  include OrgPersonDrawer

  skip_before_action :set_person, only: :new

  # GET /tenant/org_graph/people/:org_person_id/leaving/new
  #
  # Open to whoever may change the person's status from the drawer, and still
  # to them once they mark a hire as left before starting; anyone else, and an
  # id that names no one, is refused alike.
  def new
    authorize :org_graph, :edit_structure?
    person = begin
      Person.find(params[:org_person_id])
    rescue ActiveRecord::RecordNotFound
      nil
    end
    rights = person && OrgGraphPolicy::StatusRights.new(policy(:org_graph), person)
    raise Pundit::NotAuthorizedError, query: :mark_status?, record: :org_graph, policy: policy(:org_graph) unless rights&.leaving?

    render Views::Tenant::OrgGraph::LeavingView.new(
      person:, rights:,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      alert: flash[:drawer_alert]
    )
  end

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

  def drawer_path = params[:from] == "leaving" ? new_tenant_org_person_leaving_path(@person) : super

  def left_notice(marked)
    return "Marked #{@person.name} as left on #{day(marked[:effective_on])}." if marked[:changed]

    "#{@person.name} was already marked as left on #{day(marked[:effective_on])}; nothing changed."
  end
end
