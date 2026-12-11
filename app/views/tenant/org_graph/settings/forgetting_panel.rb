# frozen_string_literal: true

# "Forgetting": how many years after someone leaves the Org Graph erases their
# name and identifiers, and whether that happens on a schedule. Who would go
# today loads in a frame after the page, as counting them asks the HRIS who
# is still there.
class Views::Tenant::OrgGraph::Settings::ForgettingPanel < Views::Base
  include Views::Tenant::OrgGraph::Settings::FormHelpers

  YEARS = [ 1, 2, 3, 5, 7, 10, 15, 20 ].freeze

  # @param settings [TenantRetentionSetting]
  # @param key_set [Boolean] whether this server holds the key forgetting needs
  # @param can_set_retention [Boolean] whether the viewer may change the retention period
  # @param can_forget [Boolean] whether the viewer may forget people and run the schedule
  def initialize(settings:, key_set:, can_set_retention:, can_forget:)
    @settings = settings
    @key_set = key_set
    @can_set_retention = can_set_retention
    @can_forget = can_forget
  end

  def view_template
    render Components::Kit::Card.new(title: "Forgetting", heading_level: :h2, id: "org-graph-forgetting") do |card|
      card.body do
        p(class: "text-sm text-muted") do
          "Some time after a person leaves, the Org Graph erases their name and identifiers. " \
            "Their history stays, shown as a former member."
        end
        retention_form if @can_set_retention
        schedule if @can_forget
      end
    end
  end

  private

  def retention_form
    settings_form(tenant_org_graph_settings_retention_path, method: :patch, class: "mt-4 flex flex-wrap items-end gap-2") do
      div(class: "flex flex-col gap-1") do
        label(for: "org-graph-retention", class: "text-sm font-medium text-default") { "Forget leavers after" }
        select(id: "org-graph-retention", name: "retention", class: Components::Kit::Field::SELECT) do
          (YEARS | [ years ].compact).sort.each do |choice|
            option(value: choice, selected: choice == years) { "#{choice} #{'year'.pluralize(choice)}" }
          end
          option(value: "never", selected: years.nil?) { "Never" }
        end
      end
      render Components::Kit::Button.new(variant: :outline, tone: :neutral, type: :submit, id: "org-graph-retention-save") { "Save" }
    end
  end

  def schedule
    div(id: "org-graph-forgetting-schedule", class: "mt-4 space-y-3 text-sm") do
      missing_key unless @key_set
      if @settings.scheduled_forgetting
        scheduled
      elsif @key_set && years.nil?
        p(class: "text-default") { "Nobody is forgotten while this is set to never." }
      elsif @key_set
        render Views::Tenant::OrgGraph::Settings::ForgettingDueFrame.new(src: tenant_org_graph_settings_forgetting_due_path)
      end
    end
  end

  def missing_key
    render Components::Kit::Alert.new(tone: :warning, title: "Forgetting isn't set up") do
      "This server has no key to forget with, so nobody can be forgotten yet. " \
        "Ask whoever runs Espalia to add it."
    end
  end

  def scheduled
    p(class: "text-default") do
      plain "Scheduled forgetting is on"
      plain " since #{@settings.enabled_at.to_date.to_fs(:long)}" if @settings.enabled_at
      plain ", when #{enabled_by} turned it on" if @settings.enabled_by
      plain(years.nil? ? ", but nobody is forgotten while the period is never." : ". Each leaver is forgotten once their date comes.")
    end
    settings_form(tenant_org_graph_settings_forgetting_schedule_path, method: :delete) do
      render Components::Kit::Button.new(variant: :outline, tone: :danger, type: :submit, id: "org-graph-forgetting-off") do
        "Turn off scheduled forgetting"
      end
    end
  end

  def years = @settings.retention_years

  def enabled_by
    person = @settings.enabled_by
    person.forgotten? ? "a former member" : person.name
  end
end
