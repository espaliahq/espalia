# frozen_string_literal: true

# The Global admin audit: every change to the flag that makes an account an
# admin in every tenant, newest first. Times are UTC, since the rows belong to
# no tenant and so to no tenant's time zone.
class Views::Settings::GlobalAdminChanges::IndexView < Views::Base
  SOURCES = {
    "admin_task" => "bin/rails admin:create",
    "seed" => "Seed",
    "console" => "Changed by hand",
    "baseline" => "Already an admin when the audit began"
  }.freeze

  # @param changes [Array<Hash>] as {Operations::System::GlobalAdminChanges} returns them
  # @param page [Integer]
  # @param pages [Integer]
  # @param total [Integer]
  # @param user [User, nil]
  # @param current_tenant [Tenant, nil]
  # @param tenants [Array<Tenant>]
  def initialize(changes:, page:, pages:, total:, user: nil, current_tenant: nil, tenants: [])
    @changes = changes
    @page = page
    @pages = pages
    @total = total
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  def view_template
    render Components::Shell::PageLayout.new(user: @user, current_tenant: @current_tenant, tenants: @tenants) do
      div(class: "max-w-2xl mx-auto") do
        page_header
        @changes.empty? ? empty_state : change_list
      end
    end
  end

  private

  def page_header
    div(class: "mb-6") do
      h1(class: "text-2xl font-bold text-default") { "Global admin audit" }
      p(class: "mt-1 text-sm text-muted") do
        "Every time an account became a global admin or stopped being one. A global admin is an admin in every workspace."
      end
    end
  end

  def empty_state
    render Components::Kit::EmptyState.new(title: "No changes yet")
  end

  def change_list
    render Components::Kit::Card.new do |card|
      card.body do
        ul(class: "divide-y divide-subtle", id: "global-admin-changes") do
          @changes.each { change_row(it) }
        end
      end
    end
    pager if @pages > 1
  end

  def change_row(change)
    li(class: "py-3 first:pt-0 last:pb-0 flex flex-col gap-1") do
      div(class: "flex flex-wrap items-center gap-2") do
        account(change[:account])
        verdict(change[:global_admin])
      end
      p(class: "text-sm text-muted") do
        plain SOURCES.fetch(change[:source], change[:source])
        plain " · "
        time(datetime: change[:changed_at]) { Time.iso8601(change[:changed_at]).utc.strftime("%-d %b %Y, %H:%M UTC") }
      end
    end
  end

  def account(account)
    if account[:deleted]
      span(class: "font-medium text-muted break-all") { "A deleted account (#{account[:id]})" }
    else
      span(class: "font-medium text-default break-all") { account[:email] }
    end
  end

  def verdict(global_admin)
    if global_admin
      render Components::Kit::Badge.new("Made a global admin", tone: :warning)
    else
      render Components::Kit::Badge.new("No longer a global admin", tone: :neutral)
    end
  end

  def pager
    div(class: "mt-4 flex flex-wrap items-center justify-between gap-2") do
      span(class: "text-xs text-muted tabular-nums") { "#{@total} changes" }
      div(class: "flex items-center gap-2") do
        page_link("← Newer", (@page - 1 if @page > 1))
        span(class: "text-xs text-muted tabular-nums") { "Page #{@page} of #{@pages}" }
        page_link("Older →", (@page + 1 if @page < @pages))
      end
    end
  end

  # @param page [Integer, nil] nil renders a disabled placeholder
  def page_link(label, page)
    render Components::Kit::Button.new(
      variant: :outline, size: :xs, role: "link", disabled: page.nil?,
      href: settings_global_admin_changes_path(page: page || @page)
    ) { label }
  end
end
