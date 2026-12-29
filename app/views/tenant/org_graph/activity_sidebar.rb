# frozen_string_literal: true

# The opened unit's activity ([#137](https://github.com/espaliahq/espalia/issues/137)), in the Units view's side panel: a group per
# cause, newest first, saying who made it, what it did, when it took effect
# and when the Org Graph learned it. A group of several parts opens to show
# them. "Change it back" appears where the reader may, and the reason where
# they may not. When asked, or in a tenant with no units yet, it shows the
# organisation's own activity instead, such as who was made an Org Graph editor.
class Views::Tenant::OrgGraph::ActivitySidebar < Views::Base
  include Phlex::Rails::Helpers::Routes
  include Views::Tenant::OrgGraph::KeepsComparison

  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  # The side panel that holds it.
  ID = "org-graph-sidebar"

  # The `activity` param that opens the organisation's activity beside a unit.
  ORGANISATION = "organisation"

  # Shown when the reporting-line changes took too long to read.
  LINES_UNAVAILABLE = "Reporting-line changes couldn't be loaded just now, so only this unit's own changes are listed."

  PAGE_UNAVAILABLE = "The reporting-line changes couldn't be read in time, so this page can't be shown."

  # @param feed [OrgGraph::ActivityFeed]
  # @param open_unit [OrgUnit, nil] the unit open beside it, which the organisation's feed links back to
  # @param organisation [Boolean] whether the reader may open the organisation's activity
  # @param retired_units [Array<OrgUnit>] the unit's retired sub-units the reader may open (#790)
  def initialize(feed:, organisation:, open_unit: feed.unit, retired_units: [])
    @feed = feed
    @open_unit = open_unit
    @organisation = organisation
    @retired_units = retired_units
  end

  # @return [String] the side panel's heading
  def title = @feed.organisation? ? "Organisation activity" : "Activity"

  def view_template
    div do
      retired_heading
      if @feed.page_unavailable?
        page_unavailable
      else
        entries
        pages
      end
      retired_sub_units
      switch_link
    end
  end

  private

  def empty_text
    return "Changes to who may edit the Org Graph appear here." if @feed.organisation?

    "Changes to #{@feed.unit.name} appear here as the Org Graph learns of them."
  end

  def list_name = @feed.organisation? ? "Organisation activity" : "Activity in #{@feed.unit.name}"

  def entries
    if @feed.lines_unavailable?
      div(class: "mb-3") { render Components::Kit::Alert.new(tone: :warning, size: :sm) { LINES_UNAVAILABLE } }
    end
    if @feed.items.empty?
      render Components::Kit::EmptyState.new(title: @feed.lines_unavailable? ? "No stored activity on this page" : "No activity yet", size: :panel) { empty_text }
    else
      ol(class: "divide-y divide-subtle", aria: { label: "#{list_name}, newest first" }) do
        @feed.items.each { |item| group_row(item) }
      end
    end
  end

  def retired? = @feed.unit&.retired?

  def retired_heading
    return unless retired?

    div(class: "mb-3") do
      h3(class: "text-sm font-semibold text-default") { @feed.unit.name }
      p(class: "text-xs text-muted") do
        plain "Retired "
        time(datetime: @feed.unit.retired_on.iso8601) { day(@feed.unit.retired_on) }
      end
    end
  end

  def retired_sub_units
    return if @retired_units.empty?

    section(class: "mt-4 border-t border-subtle pt-3", aria: { labelledby: "retired-sub-units" }) do
      h3(id: "retired-sub-units", class: "text-xs font-semibold text-muted") { "Retired sub-units" }
      ul(class: "mt-1 space-y-1 text-sm") do
        @retired_units.each do |unit|
          li do
            a(href: tenant_org_retired_unit_path(unit.id, **compared), class: "text-link hover:text-link-hover underline") { unit.name }
            plain " · retired #{day(unit.retired_on)}"
          end
        end
      end
    end
  end

  def page_unavailable
    render Components::Kit::Alert.new(tone: :warning, size: :sm) do
      plain "#{PAGE_UNAVAILABLE} "
      page_link("Go back to the first page", 1)
      plain ", or try again shortly."
    end
  end

  def switch_link
    return unless @open_unit && @organisation

    label, params = @feed.organisation? ? [ "Back to #{@open_unit.name}'s activity", {} ] : [ "Organisation activity", { activity: ORGANISATION } ]
    p(class: "mt-4 text-sm") do
      a(href: tenant_org_graph_path(unit: @open_unit.id, **params, **compared),
        class: "text-link hover:text-link-hover underline") { label }
    end
  end

  def group_row(item)
    group = item.group
    li(id: "activity-#{group.cause_id.parameterize}", class: "py-3 first:pt-0 last:pb-0") do
      div(class: "flex flex-wrap items-baseline gap-x-2 gap-y-1") do
        p(class: "text-sm font-medium text-default") { item.headline }
        render Components::Kit::Badge.new("Changed back", tone: :neutral) if group.changed_back?
      end
      when_line(item.parts.first)
      plan_reference(group)
      parts(item) if item.parts.many?
      change_back(item)
    end
  end

  def when_line(part, css: "mt-0.5")
    entry = part.entry
    p(class: "#{css} text-xs text-muted") do
      plain "#{part.by} · " if part.by
      if entry.effective_on
        plain(part.by ? "took effect " : "Took effect ")
        time(datetime: entry.effective_on.iso8601) { day(entry.effective_on) }
        plain ", "
      end
      plain "learned "
      time(datetime: entry.learned_at.iso8601) { learned(entry.learned_at) }
    end
  end

  def plan_reference(group)
    return unless group.plan_id

    p(class: "mt-0.5 text-xs text-muted") do
      plain "From plan "
      reference_id(group.plan_id)
      if group.plan_change_id
        plain ", change "
        reference_id(group.plan_change_id)
      end
    end
  end

  # A UUID v7 starts with its timestamp, which plans made in the same minute
  # share, so a shortened one shows its random tail.
  def reference_id(id)
    short = id.match?(UUID) ? "…#{id.last(8)}" : id
    code(class: "font-mono", title: id) { short }
  end

  def parts(item)
    details(class: "mt-2") do
      summary(class: "text-xs text-link hover:text-link-hover") { "Show #{item.parts.size} parts" }
      ul(class: "mt-2 space-y-2 border-l border-subtle pl-3") do
        item.parts.each do |part|
          li(id: "activity-entry-#{part.entry.id}") do
            p(class: "text-sm text-default") { part.description }
            when_line(part, css: "")
            entry_change_back(part)
          end
        end
      end
    end
  end

  def change_back(item)
    return if item.group.changed_back? || !@feed.change_back?

    if item.changeable?
      if item.whole_cause?
        change_back_form(item.parts.one? && item.unit_count == 1 ? "Change it back" : "Change it all back", cause_id: item.group.cause_id)
      else
        change_back_form("Change it back", entry_id: item.parts.first.entry.id)
      end
      change_back_notes(item)
    elsif item.held_types.any?
      held_types_form(item)
      change_back_notes(item)
    else
      refusal(item.refusal)
    end
  end

  def change_back_notes(item)
    if item.unit_count > 1
      p(class: "mt-1 text-xs text-muted") { "This changes it back in all #{item.unit_count} units it touched." }
    end
    return unless item.ends_kept.positive?

    p(class: "mt-1 text-xs text-muted") { "#{OrgGraph::ActivityFeed.last_days(item.ends_kept)} will stay where #{item.ends_kept == 1 ? 'it is' : 'they are'}." }
  end

  HELD_CHOICES = { "new_id" => ->(name) { "Bring #{name} back under a new id" }, "leave_out" => ->(name) { "Leave #{name} out" } }.freeze

  def held_types_form(item)
    p(class: "mt-1 text-xs text-muted") { item.refusal.sub(OrgGraph::ChangeBackHandler::HELD_CHOICE, ".") }
    change_back_form("Change it all back", cause_id: item.group.cause_id) do
      item.held_types.each do |level_id, name|
        fieldset(class: "mt-1") do
          legend(class: "sr-only") { "#{name}, a type another structure held" }
          HELD_CHOICES.slice(*held_choices(item, level_id)).each do |choice, text|
            label(class: "flex items-center gap-2 py-1 text-xs text-default") do
              input(type: "radio", name: "held_types[#{level_id}]", value: choice, checked: choice == "new_id",
                    class: Components::Kit::Field::RADIO)
              plain text.call(name)
            end
          end
        end
      end
    end
  end

  def held_choices(item, level_id) = item.kept_types.include?(level_id) ? [ "new_id" ] : HELD_CHOICES.keys

  def entry_change_back(part)
    return if (part.entry.changed_back? && !part.entry.redone?) || !@feed.change_back?

    part.changeable? ? change_back_form("Change this back", entry_id: part.entry.id) : refusal(part.refusal)
  end

  def change_back_form(label, entry_id: nil, cause_id: nil, &choices)
    form(action: change_back_tenant_org_graph_path, method: "post", class: "mt-1") do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      input(type: "hidden", name: "unit", value: @open_unit&.id)
      input(type: "hidden", name: "activity", value: ORGANISATION) if @feed.organisation?
      input(type: "hidden", name: "activity_page", value: @feed.page) if @feed.page > 1
      comparison_fields
      if entry_id
        input(type: "hidden", name: "entry_id", value: entry_id)
      else
        input(type: "hidden", name: "cause_id", value: cause_id)
      end
      choices&.call
      render Components::Kit::Button.new(variant: :link, tone: :brand, size: :sm, compact: true, type: :submit) { label }
    end
  end

  def refusal(reason)
    p(class: "mt-1 text-xs text-muted") { "Can't change back: #{reason.delete_suffix('.')}" }
  end

  def pages
    return unless @feed.page > 1 || @feed.next_page?

    nav(class: "mt-4 flex justify-between text-sm", aria: { label: "Activity pages" }) do
      page_link("Newer", @feed.page - 1) if @feed.page > 1
      page_link("Older", @feed.page + 1, css: "ml-auto") if @feed.next_page?
    end
  end

  def page_link(label, page, css: "")
    href = if retired?
      tenant_org_retired_unit_path(@feed.unit.id, activity_page: page, **compared)
    else
      tenant_org_graph_path(unit: @open_unit&.id, activity: (ORGANISATION if @feed.organisation?), activity_page: page, **compared)
    end
    a(href:,
      class: "#{css} text-link hover:text-link-hover underline") { label }
  end

  def day(date) = date.year == tenant.today.year ? date.strftime("%-d %b") : date.strftime("%-d %b %Y")

  def learned(at)
    business_day, local = tenant.day_then(at), at.in_time_zone(tenant.zone_then(at))
    clock = local.strftime("%H:%M")
    local.to_date == business_day ? "#{day(business_day)} at #{clock}" : "#{day(business_day)} (#{day(local.to_date)} at #{clock})"
  end

  def tenant = @tenant ||= Tenant.current!
end
