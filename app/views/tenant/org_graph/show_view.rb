# frozen_string_literal: true

# The Org Graph's Units view ([#80](https://github.com/espaliahq/espalia/issues/80)):
# the unit tree beside the unit it opens, its sub-units as cards of members,
# and the people in no team below.
#
# A drawer and a sidebar each have a slot. The controller hands in whichever
# a request opens: a drawer already wrapped in Drawer chrome, and the activity,
# which renders in a Kit::SidePanel the viewer can close
# ([#529](https://github.com/espaliahq/espalia/issues/529)). Compare with a date
# ([#139](https://github.com/espaliahq/espalia/issues/139)) hands in a bar for
# under the heading, and a comparison the tree and the cards mark.
class Views::Tenant::OrgGraph::ShowView < Views::Base
  include Views::Tenant::OrgGraph::KeepsComparison

  SIDEBAR_URL_KEY = "sidebar"

  # Remembers per account whether the activity is open.
  #
  # @param user [User]
  # @return [String]
  def self.sidebar_cookie(user) = "org_graph_activity_open_#{user.id}"

  # A retired unit's page is its activity (#790), so closing the panel on the
  # Units view mustn't hide it there.
  #
  # @param user [User]
  # @return [String]
  def self.retired_sidebar_cookie(user) = "org_graph_retired_activity_open_#{user.id}"

  # @param overview [OrgGraph::UnitsOverview]
  # @param user [User]
  # @param current_tenant [Tenant]
  # @param tenants [Array<Tenant>]
  # @param drawer [Phlex::SGML, nil] a component that renders a Drawer
  # @param sidebar [Views::Tenant::OrgGraph::ActivitySidebar, nil] the activity, for the side panel
  # @param sidebar_open [Boolean] whether the side panel renders open; see Kit::SidePanel.open?
  # @param sidebar_cookie [String, nil] where the panel's open or closed is remembered;
  #   {.sidebar_cookie} when nil
  # @param comparison_bar [Phlex::SGML, nil] the comparison's controls and counts
  # @param comparison [OrgGraph::Comparison]
  # @param confirmations [OrgGraphPolicy::Confirmations, nil] stale flags for the members shown (#142)
  # @param viewer [OrgGraphPolicy::Viewer] the shell, Settings and people's drawers
  # @param retired_roots [Views::Tenant::OrgGraph::RetiredRoots, nil] under the tree
  def initialize(overview:, user:, current_tenant:, viewer:, tenants: [], drawer: nil, sidebar: nil,
                 sidebar_open: true, sidebar_cookie: nil, comparison_bar: nil, comparison: OrgGraph::Comparison::NONE,
                 confirmations: nil, retired_roots: nil)
    @overview = overview
    @retired_roots = retired_roots
    @viewer = viewer
    @confirmations = confirmations
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
    @drawer = drawer
    @sidebar = sidebar
    @sidebar_open = sidebar_open
    @sidebar_cookie = sidebar_cookie || self.class.sidebar_cookie(user)
    @comparison_bar = comparison_bar
    @comparison = comparison
  end

  def view_template
    shell do
      # From `lg` up the drawer sits over the right of the page, so the page
      # makes room for it rather than hiding the cards beneath.
      div(class: ("lg:pr-[30rem]" if @drawer)) do
        @sidebar ? with_side_panel : page
      end

      render @drawer if @drawer
    end
  end

  private

  def with_side_panel
    render Components::Kit::SidePanel.new(id: Views::Tenant::OrgGraph::ActivitySidebar::ID, title: @sidebar.title,
                                          open: @sidebar_open, cookie: @sidebar_cookie,
                                          url_key: SIDEBAR_URL_KEY, closed_when_narrow: true) do |panel|
      panel.wrap do
        heading { render Components::Kit::SidePanel::Toggle.new(controls: Views::Tenant::OrgGraph::ActivitySidebar::ID, open: @sidebar_open) { "Activity" } }
        render @comparison_bar if @comparison_bar
        div(class: "mt-6") { panel.columns }
      end
      panel.main { units }
      panel.body { render @sidebar }
    end
  end

  def page
    heading
    render @comparison_bar if @comparison_bar
    div(class: "mt-6") { units }
  end

  def levels_rebuilding
    return unless @viewer.editor? && @overview.person_levels.rebuilding?

    render(Components::Kit::Alert.new(tone: :warning, role: "status", class: "mb-6", data: { levels_rebuilding: true })) { LEVELS_REBUILDING }
  end

  def heading(&toggle)
    render Components::Kit::SectionHeading.new(
      "Org Graph",
      subtitle: "Units and who is in each, as the Org Graph knows them today. Open a unit to change it."
    ) do |heading|
      if toggle || @viewer.settings? || @viewer.create_top?
        heading.action do
          div(class: "flex flex-wrap items-center gap-2") do
            toggle&.call
            if @viewer.create_top?
              render Components::Kit::Button.new(variant: :outline, tone: :neutral, size: :sm,
                                                 href: new_tenant_org_unit_creation_path(**compared)) { "New unit" }
            end
            if @viewer.settings?
              render Components::Kit::Button.new(variant: :outline, tone: :neutral, size: :sm, href: tenant_org_graph_settings_path) { "Settings" }
            end
          end
        end
      end
    end
  end

  LEVELS_REBUILDING = "Levels aren't shown: the Org Graph is being rebuilt. Try again in a minute."

  def units
    levels_rebuilding
    div(class: "flex flex-col lg:flex-row gap-6") do
      if @overview.any_units?
        render Views::Tenant::OrgGraph::UnitTree.new(overview: @overview, tray_id: Views::Tenant::OrgGraph::Tray::ID,
                                                         comparison: @comparison, retired_roots: @retired_roots)
        div(class: "flex-1 min-w-0 space-y-6") do
          if @overview.selected
            render Views::Tenant::OrgGraph::UnitPanel.new(overview: @overview, comparison: @comparison,
                                                          confirmations: @confirmations, viewer: @viewer)
          else
            p(class: "text-sm text-muted") do
              if @retired_roots&.open?
                "No unit is open, as this retired unit sat at the top of the tree."
              else
                "No unit is open, as nothing above this retired unit is still in the tree."
              end
            end
          end
          tray
        end
      else
        div(class: "flex-1 min-w-0 space-y-6") do
          render Components::Kit::EmptyState.new(title: "No units yet") do
            "Units appear here once the Org Graph holds the organisation's structure."
          end
          render @retired_roots if @retired_roots
          tray
        end
      end
    end
  end

  def shell(&)
    render(Views::Tenant::OrgGraph::Shell.new(viewer: @viewer, user: @user, current_tenant: @current_tenant, tenants: @tenants), &)
  end

  def tray
    render Views::Tenant::OrgGraph::Tray.new(people: @overview.unplaced, levels: @overview.person_levels,
                                             unit_id: @overview.selected&.id, viewer: @viewer)
  end
end
