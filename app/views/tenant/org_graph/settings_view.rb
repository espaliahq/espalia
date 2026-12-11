# frozen_string_literal: true

# The Org Graph's settings
# ([#126](https://github.com/espaliahq/espalia/issues/126)): where its facts
# and levels come from, on the left, and who may change it, on the right. Stacked on a phone. Each
# other panel shows to whoever may make its writes, so an editor sees the unit
# types and freshness ([#781](https://github.com/espaliahq/espalia/issues/781)).
class Views::Tenant::OrgGraph::SettingsView < Views::Base
  # @param sources [Hash] as Operations::OrgGraph::Sources returns it
  # @param panels [Hash{Symbol => Boolean}] whether :sources, :handover, :editors, :forgetting, :retention and :forget show
  # @param editors [Hash, nil] as Operations::OrgGraph::Editors returns it, when the editors panel shows
  # @param editor_candidates [Array<Person>]
  # @param forgetting [Hash, nil] the Forgetting panel's arguments, when it shows
  # @param can_edit_taxonomy [Boolean] whether the viewer may add and move levels
  # @param viewer [OrgGraphPolicy::Viewer] whose rights pick the shell and the subtitle
  # @param user [User]
  # @param current_tenant [Tenant]
  # @param tenants [Array<Tenant>]
  def initialize(sources:, panels:, editors:, editor_candidates:, forgetting:, viewer:, user:, current_tenant:,
                 can_edit_taxonomy: false, tenants: [])
    @sources = sources
    @panels = panels
    @editors = editors
    @editor_candidates = editor_candidates
    @forgetting = forgetting
    @can_edit_taxonomy = can_edit_taxonomy
    @viewer = viewer
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  def view_template
    render Views::Tenant::OrgGraph::Shell.new(viewer: @viewer, user: @user, current_tenant: @current_tenant, tenants: @tenants) do
      a(href: tenant_org_graph_path, class: "text-sm text-muted hover:text-default transition-colors") { "← Org Graph" }
      h1(class: "mt-2 text-2xl font-bold text-default") { "Org Graph settings" }
      p(class: "mt-1 text-sm text-muted") { subtitle }

      div(class: "mt-6 grid gap-6 lg:grid-cols-3") do
        div(class: "lg:col-span-2 space-y-6 min-w-0") { left_column }
        div(class: "space-y-6 min-w-0") { right_column }
      end
    end
  end

  private

  def subtitle
    return "The Org Graph's unit types, and how long a fact stays fresh." unless @viewer.admin?

    "Where the Org Graph's facts come from, how long it keeps them, and who may change it."
  end

  def left_column
    render Views::Tenant::OrgGraph::Settings::SourcesPanel.new(hris: @sources[:hris], facts: @sources[:facts]) if @panels[:sources]
    render Views::Tenant::OrgGraph::Settings::LevelsPanel.new(
      hris: @sources[:hris], levels: @sources[:levels], can_edit_taxonomy: @can_edit_taxonomy,
      can_choose_source: @panels[:sources], shows_handover: @panels[:handover]
    )
    render Views::Tenant::OrgGraph::Settings::HandoverPanel.new(hris: @sources[:hris], levels: @sources[:levels]) if @panels[:handover]
    Array(@sources[:structures]).each do |structure|
      render Views::Tenant::OrgGraph::Settings::LevelsPanel.new(
        hris: @sources[:hris], levels: structure[:levels], can_edit_taxonomy: @can_edit_taxonomy,
        structure: structure.slice(:unit_id, :name)
      )
    end
  end

  def right_column
    render Views::Tenant::OrgGraph::Settings::EditorsPanel.new(editors: @editors, candidates: @editor_candidates) if @panels[:editors]
    render Views::Tenant::OrgGraph::Settings::FreshnessPanel.new(freshness: @sources[:freshness])
    render Views::Tenant::OrgGraph::Settings::ForgettingPanel.new(**@forgetting) if @panels[:forgetting]
  end
end
