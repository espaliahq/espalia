# frozen_string_literal: true

# Marks one person as left from a page of its own ([#1118](https://github.com/espaliahq/espalia/issues/1118)).
# It reads only the person and their stream, never the units, so it opens
# while a structure rebuild holds the Units view and its drawers.
class Views::Tenant::OrgGraph::LeavingView < Views::Base
  include Phlex::Rails::Helpers::Routes

  INPUT_ID = "org-person-left-on"

  # @param person [Person]
  # @param rights [OrgGraphPolicy::StatusRights] the viewer's, which allow a status change
  # @param viewer [OrgGraphPolicy::Viewer] whose rights pick the shell
  # @param user [User]
  # @param current_tenant [Tenant]
  # @param tenants [Array<Tenant>]
  # @param alert [String, nil] why the last leaving was refused
  def initialize(person:, rights:, viewer:, user:, current_tenant:, tenants: [], alert: nil)
    @person = person
    @rights = rights
    @viewer = viewer
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
    @alert = alert
  end

  def view_template
    render Views::Tenant::OrgGraph::Shell.new(viewer: @viewer, user: @user, current_tenant: @current_tenant, tenants: @tenants) do
      render Components::Kit::SectionHeading.new("Record a leaving", subtitle: @person.name)
      render Components::Kit::Alert.new(tone: :danger, role: "alert", id: "org-person-leaving-alert", class: "mb-4") { @alert } if @alert
      render Components::Kit::Card.new(title: @rights.left? ? "Marked as left" : "Mark #{@person.name} as left") do |card|
        card.body { @rights.left? ? held : leaving_form }
      end
    end
  end

  private

  def held
    p(class: "text-sm text-default") { "#{@person.name} is marked as left on #{I18n.l(@rights.left_on, format: '%-d %b %Y')}." }
    p(class: "mt-2 text-sm text-muted") do
      @rights.status? ? "To mark them as returned, open them in the Units view." : "They left before starting, so they can't be marked as returned."
    end
  end

  def leaving_form
    form(action: tenant_org_person_leaving_path(@person), method: "post", class: "space-y-4 max-w-xl") do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      input(type: "hidden", name: "from", value: "leaving")
      p(id: "#{INPUT_ID}-hint", class: "text-sm text-muted") do
        Views::Tenant::OrgGraph::PersonDrawer.leaving_explanation(@person.name, pending: @rights.pending?)
      end
      div do
        label(for: INPUT_ID, class: "block text-sm font-medium text-default") { "Leaving date" }
        input(type: "date", id: INPUT_ID, name: "left_on", value: Tenant.today.iso8601, max: Tenant.today.iso8601, required: true,
              class: "#{Components::Kit::Field::INPUT} mt-1 sm:w-48", aria: { describedby: "#{INPUT_ID}-hint" })
      end
      render Components::Kit::Button.new(variant: :solid, tone: :danger, size: :sm, type: :submit) { "Mark #{@person.name} as left" }
    end
  end
end
