# frozen_string_literal: true

# The Org Graph's Units view (#80): the unit tree, the members of the unit
# opened, the people in no team, and the opened unit's activity beside them,
# where a change can be changed back (#137). With `activity=organisation`, or
# in a tenant with no units yet, the sidebar shows the organisation's own
# activity instead, behind the same check as the rest. With a date picked it marks what
# changed since (#139).
#
class Tenant::OrgGraphsController < ApplicationController
  include OrgGraphComparison
  include PlainParam
  include OrgUnitsGate

  # GET /tenant/org_graph
  def show
    authorize_units!
    unit_id = plain_param(:unit)
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: unit_id)
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: tenants_for_user,
      sidebar: activity_sidebar(overview),
      sidebar_open: Components::Kit::SidePanel.open?(
        url: params[Views::Tenant::OrgGraph::ShowView::SIDEBAR_URL_KEY],
        cookie: cookies[Views::Tenant::OrgGraph::ShowView.sidebar_cookie(current_user)], default: true
      ),
      confirmations: OrgGraphPolicy::Confirmations.for_cards(policy(:org_graph), overview),
      retired_roots:,
      **comparison_slots(unit_id:)
    )
  end

  # POST /tenant/org_graph/change_back
  def change_back
    authorize :org_graph, :edit_structure?
    if params[:entry_id].present?
      Operations::OrgGraph::ChangeBack.call(context: pundit_user, params: { entry_id: params[:entry_id] })
      redirect_to activity_path, notice: "Changed back."
    else
      result = Operations::OrgGraph::ChangeBackGroup.call(context: pundit_user, params: { cause_id: params[:cause_id] })
      redirect_to activity_path, notice: changed_back_notice(result[:left_out].pluck(:person_id))
    end
  rescue Operations::Base::ParameterError, OrgGraph::Authorization::Refused => e
    redirect_to activity_path, alert: e.message
  end

  private

  def changed_back_notice(left_out_ids)
    return "Changed back." if left_out_ids.empty?

    who = OrgGraph::ActivityFeed.left_out(left_out_ids)
    "Changed back. #{who} stayed out, as they weren't here on every day since."
  end

  # A unit still retired after a change back reopens its own activity.
  def activity_path
    page = activity_page_param
    unit_id = plain_param(:unit)
    if unit_id && OrgUnit.find_by(id: unit_id)&.retired?
      return tenant_org_retired_unit_path(unit_id, activity_page: (page if page.to_i <= OrgGraph::ActivityFeed::MAX_PAGE), **comparison_params)
    end

    tenant_org_graph_path(unit: plain_param(:unit), activity: plain_param(:activity),
                          activity_page: (page if page.to_i <= OrgGraph::ActivityFeed::MAX_PAGE), **comparison_params)
  end

  def activity_page_param = plain_param(:activity_page)&.then { it if it.match?(/\A\d+\z/) }

  # The organisation's activity is for admins and editors, so anyone else
  # sees the opened unit's, or no sidebar while none is open.
  def activity_sidebar(overview)
    allowed = policy(:org_graph).edit_structure?
    organisation = overview.selected.nil? || (allowed && params[:activity] == Views::Tenant::OrgGraph::ActivitySidebar::ORGANISATION)
    return if organisation && !allowed

    page = activity_page_param&.to_i || 1
    raise ActionController::BadRequest, "activity_page must be at most #{OrgGraph::ActivityFeed::MAX_PAGE}" if page > OrgGraph::ActivityFeed::MAX_PAGE

    feed = OrgGraph::ActivityFeed.new(unit: (overview.selected unless organisation), actor: pundit_user, page:)
    retired_units = organisation ? [] : OrgGraph::RetiredUnits.new(policy(:org_graph)).beneath(overview.selected)
    Views::Tenant::OrgGraph::ActivitySidebar.new(feed:, open_unit: overview.selected, organisation: allowed, retired_units:)
  end

  # @return [Array<Tenant>]
  def tenants_for_user
    ActsAsTenant.without_tenant { current_user.tenants.to_a }
  end
end
