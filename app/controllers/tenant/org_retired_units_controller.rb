# frozen_string_literal: true

# A retired unit's activity (#790), beside its parent in the Units view, where
# its retirement can be changed back. Anyone the Units view admits may read
# it, as they read it there on its last day; a unit they can't open, a live
# unit and an id that names none all answer as not found.
class Tenant::OrgRetiredUnitsController < ApplicationController
  include OrgGraphComparison
  include PlainParam
  include OrgUnitsGate

  SIDEBAR = Views::Tenant::OrgGraph::ShowView::SIDEBAR_URL_KEY

  # GET /tenant/org_graph/retired_units/:id
  def show
    authorize_units!
    unit = retired_unit(params.expect(:id))
    retired = OrgGraph::RetiredUnits.new(policy(:org_graph))
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: live_parent(unit)&.id, fallback: false)
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      sidebar: Views::Tenant::OrgGraph::ActivitySidebar.new(feed: activity(unit), open_unit: unit, organisation: false,
                                                            retired_units: retired.beneath(unit)),
      sidebar_open: Components::Kit::SidePanel.open?(url: params[SIDEBAR], cookie: cookies[sidebar_cookie], default: true),
      sidebar_cookie:,
      confirmations: OrgGraphPolicy::Confirmations.for_cards(policy(:org_graph), overview),
      retired_roots: retired_roots(open_id: unit.id),
      **comparison_slots(unit_id: overview.selected&.id, path: tenant_org_retired_unit_path(unit))
    )
  end

  private

  def sidebar_cookie = Views::Tenant::OrgGraph::ShowView.retired_sidebar_cookie(current_user)

  # Its parent may have retired after it, so the nearest unit above it still in the tree.
  def live_parent(unit)
    parent = unit.parent
    parent = parent.parent while parent&.retired?
    parent
  end

  def activity(unit)
    page = plain_param(:activity_page).to_i.clamp(1..)
    raise ActionController::BadRequest, "activity_page must be at most #{OrgGraph::ActivityFeed::MAX_PAGE}" if page > OrgGraph::ActivityFeed::MAX_PAGE

    OrgGraph::ActivityFeed.new(unit:, actor: pundit_user, page:)
  end

  # A retired unit not yet replayed by a structure rebuild is looked for
  # again under the guard, so it reads as the rebuild rather than as missing.
  def retired_unit(id)
    OrgGraph::RetiredUnits.new(policy(:org_graph)).find(id)
  rescue ActiveRecord::RecordNotFound
    pundit_reset!
    structure_read { OrgGraph::RetiredUnits.new(policy(:org_graph)).find(id) }
  end
end
