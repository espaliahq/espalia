# frozen_string_literal: true

# The unit drawer (#124): opens a unit over the Units view, and renames or
# moves it. Owners and members have their own controllers.
class Tenant::OrgUnitsController < ApplicationController
  include OrgUnitDrawer

  # GET /tenant/org_graph/units/:id/edit
  def edit
    authorize :org_graph, :show_units?
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: @unit.id)
    confirmations = OrgGraphPolicy::Confirmations.for_cards(policy(:org_graph), overview)
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      confirmations:,
      drawer: Views::Tenant::OrgGraph::UnitDrawer.new(
        unit: @unit,
        overview:,
        rights: OrgGraphPolicy::UnitRights.new(policy(:org_graph), @unit, overview),
        confirmations:,
        effective_on: plain_param(:on) || Tenant.today.iso8601,
        alert: flash[:drawer_alert],
        sync_issues: policy(:integrations).show? ? HrisSyncIssue.rows(HrisSyncIssue.where(unit_id: @unit.id)) : []
      ),
      retired_roots:,
      **comparison_slots(unit_id: @unit.id)
    )
  end

  # GET /tenant/org_graph/units/:id/candidates?q=
  #
  # The person picker's typeahead for owners and members: active people in
  # the tenant, or, for a viewer who may place people here only as their
  # manager, their own reports. Job titles are for admins and editors.
  def candidates
    authorize :org_graph, :show_units?
    org_graph = policy(:org_graph)
    among = if org_graph.edit_unit?(@unit) then Person.all
    elsif org_graph.manages_someone? then pundit_user.person.all_reports.remembered
    else Person.none
    end
    render Views::Shared::PersonPickerCandidatesFrame.new(
      frame_id: params[:frame].presence_in(%w[owner-candidates member-candidates]) || "member-candidates",
      entries: OrgGraph::PersonCandidates.new.search(plain_param(:q), titles: org_graph.edit_structure?, among:),
      query: plain_param(:q)
    ), layout: false
  end

  # PATCH /tenant/org_graph/units/:id
  #
  # One form renames the unit, one changes its type and another moves it, so
  # a request carries a name, a level_id or a parent_id. A move into another
  # structure goes to its own step, unless MoveUnit would refuse the caller
  # the unit anyway (#510).
  def update
    authorize :org_graph, :show_units?
    attrs = params.expect(org_unit: [ :name, :level_id, :parent_id ])
    if attrs.key?(:level_id)
      write(notice: "Type changed.") do
        Operations::OrgGraph::ChangeUnitKind.call(context: pundit_user, params: with_date(unit_id: @unit.id, level_id: attrs[:level_id]))
      end
    elsif attrs.key?(:name)
      write(notice: "Renamed.") do
        Operations::OrgGraph::RenameUnit.call(context: pundit_user, params: with_date(unit_id: @unit.id, name: attrs[:name]))
      end
    elsif policy(:org_graph).edit_unit?(@unit) && OrgGraph::StructureCrossing.new(@unit, attrs[:parent_id]).crosses?
      redirect_to new_tenant_org_unit_structure_move_path(@unit, parent_id: attrs[:parent_id]&.downcase, on: drawer_on, **comparison_params),
                  status: :see_other
    else
      write(notice: "Moved.") do
        Operations::OrgGraph::MoveUnit.call(context: pundit_user,
                                            params: with_date(unit_id: @unit.id, parent_id: attrs[:parent_id].presence))
      end
    end
  end
end
