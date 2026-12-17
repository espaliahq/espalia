# frozen_string_literal: true

# The retired units that sat at the top of the tree, each linking to its own
# page (#874). No unit's "Retired sub-units" list can hold them.
class Views::Tenant::OrgGraph::RetiredRoots < Views::Base
  include Phlex::Rails::Helpers::Routes
  include Views::Tenant::OrgGraph::KeepsComparison

  ID = "retired-top-level-units"

  # @param units [Array<OrgUnit>] from {OrgGraph::RetiredUnits#top_level}
  # @param open_id [String, nil] the retired unit whose page this is
  def initialize(units:, open_id: nil)
    @units = units
    @open_id = open_id
  end

  # @return [Boolean] whether the page is one of these units' own
  def open? = @units.any? { it.id == @open_id }

  def view_template
    return if @units.empty?

    section(class: "mt-3 border-t border-subtle pt-3", aria: { labelledby: ID }) do
      h2(id: ID, class: "px-2 pb-1 text-xs font-semibold text-muted") { "Retired top-level units" }
      ul(class: "space-y-0.5") { @units.each { unit_link(it) } }
    end
  end

  private

  def unit_link(unit)
    open = unit.id == @open_id
    li do
      a(
        href: tenant_org_retired_unit_path(unit.id, Views::Tenant::OrgGraph::ShowView::SIDEBAR_URL_KEY => "open", **compared),
        class: [ "block rounded-md px-2 py-1.5 text-sm", open ? "bg-neutral-muted font-semibold text-default" : "text-default hover:bg-default-hover" ],
        aria: { current: open ? "page" : nil }
      ) do
        span(class: "block truncate") { unit.name }
        span(class: "block text-xs text-muted") do
          plain "Retired "
          time(datetime: unit.retired_on.iso8601) { day(unit.retired_on) }
        end
      end
    end
  end

  def day(date) = date.year == Tenant.today.year ? date.strftime("%-d %b") : date.strftime("%-d %b %Y")
end
