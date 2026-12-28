# frozen_string_literal: true

# The person drawer (#132): opens one person over the Units view, with their
# teams, employment and history. Membership changes have their own controller.
# While a rebuild holds the drawer, an admin or editor who may mark the person
# as left is sent to the leaving page instead.
class Tenant::OrgPeopleController < ApplicationController
  include OrgPersonDrawer

  # GET /tenant/org_graph/people/:id
  #
  # A manager who isn't an admin or an editor sees only their report's teams.
  def show
    authorize_person!
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: unit_param)
    facts = policy(:org_graph).edit_structure?
    profile, stale = facts ? person_read : teams_only
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      confirmations: OrgGraphPolicy::Confirmations.for_cards(policy(:org_graph), overview),
      drawer: Views::Tenant::OrgGraph::PersonDrawer.new(
        profile:,
        overview:,
        rights: OrgGraphPolicy::PersonRights.new(policy(:org_graph), @person, overview, profile.memberships),
        confirmations: OrgGraphPolicy::Confirmations.new(policy(:org_graph), overview, stale),
        facts:,
        effective_on: chosen_day || Tenant.today.iso8601,
        unit_id: unit_param,
        back: back_param,
        close_href: close_path,
        alert: flash[:drawer_alert]
      ),
      retired_roots:,
      **comparison_slots(unit_id: unit_param)
    )
  rescue ProjectionVersion::Rebuilding => e
    raise unless leaving_page?

    flash.keep(:notice)
    redirect_to new_tenant_org_person_leaving_path(@person), alert: rebuild_message(e)
  end

  private

  # Whether the viewer can still mark the person as left while a rebuild
  # holds the drawer, on the page that reads no units.
  def leaving_page?
    return false unless policy(:org_graph).edit_structure?

    rights = OrgGraphPolicy::StatusRights.new(policy(:org_graph), @person)
    rights.status? && !rights.left?
  end

  def person_read
    read = Operations::OrgGraph::PersonGet.new(context: pundit_user, params: { person_id: @person.id })
    read.call
    [ read.profile, read.stale ]
  end

  # A manager's view of their report holds no facts, so it reads no ages.
  def teams_only = [ OrgGraph::PersonProfile.new(@person), OrgGraph::StaleFacts.new(person_ids: []) ]

  def chosen_day
    plain_param(:on)&.then { Date.iso8601(it).iso8601 }
  rescue Date::Error
    nil
  end
end
