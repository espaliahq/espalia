# frozen_string_literal: true

# Per-user detail screen for tenant administrators.
#
# Section 1: identity + tenant role with promote/demote button.
# Section 2: framework collaborator assignments across all frameworks
# in the tenant. Slice 1 lists existing assignments read-only; the
# assignment form lands in slice 2.
#
class Views::Tenant::Users::ShowView < Views::Base
  # @param tenant_user [TenantUser]
  # @param person [Person, nil] nil for an account with no person yet, whose page shows only its role
  # @param collaborator_rows [Array<TenantUserCollaboratorRow>]
  # @param frameworks [Array<FrameworkState::Framework>]
  # @param last_admin [Boolean] true when this tenant_user is the only admin
  # @param no_person [Symbol, nil] why the account has no person, from {TenantUser#no_person_state}
  # @param refusal [AccountGrants::Aggregate::LinkRefused, nil] why its email couldn't link it, when it couldn't
  # @param user [User, nil]
  # @param current_tenant [Tenant, nil]
  # @param tenants [Array<Tenant>]
  def initialize(tenant_user:, person:, collaborator_rows:, frameworks:,
                 last_admin:, no_person: nil, refusal: nil, user: nil, current_tenant: nil, tenants: [])
    @tenant_user = tenant_user
    @person = person
    @collaborator_rows = collaborator_rows
    @frameworks = frameworks
    @last_admin = last_admin
    @no_person = no_person
    @refusal = refusal
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  def view_template
    render Components::Shell::TenantAdminLayout.new(
      active_section: :users,
      user: @user, current_tenant: @current_tenant, tenants: @tenants
    ) do
      back_link
      page_header
      div(class: "space-y-6") do
        identity_card
        if @person
          collaborators_card
        else
          account_card
          no_person_card
          remove_card
        end
      end
    end
  end

  private

  def back_link
    div(class: "mb-4") do
      a(href: tenant_users_path,
        class: "text-sm text-muted hover:underline") do
        plain "← All tenant users"
      end
    end
  end

  def page_header
    render Components::Kit::SectionHeading.new(
      display_name, subtitle: @tenant_user.user.email
    )
  end

  def identity_card
    render Components::Kit::Card.new(title: "Tenant role") do |card|
      card.body do
        div(class: "flex items-center justify-between") do
          current_role_summary
          role_toggle_form
        end
        if @last_admin
          p(class: "mt-3 text-xs text-warning") do
            "This is the last tenant administrator. Promote another member before demoting."
          end
        end
        if @refusal
          p(class: "mt-3 text-xs text-muted") { "Link this account to a person here to change its role." }
        elsif refused? && !@tenant_user.admin?
          p(class: "mt-3 text-xs text-muted") { "Link this account to a person here to make it an admin." }
        end
      end
    end
  end

  def current_role_summary
    div do
      p(class: "text-sm text-muted mb-1") { "Current role" }
      if @tenant_user.admin?
        render Components::Kit::Badge.new("Admin", variant: :primary)
      else
        render Components::Kit::Badge.new("Member", variant: :default)
      end
    end
  end

  def role_toggle_form
    target_role = @tenant_user.admin? ? "member" : "admin"
    label = @tenant_user.admin? ? "Demote to member" : "Promote to admin"
    disabled = @refusal.present? || (@tenant_user.admin? ? @last_admin : refused?)

    form_with_url(tenant_user_path(@tenant_user), method: :patch) do
      input(type: "hidden", name: "tenant_user[role]", value: target_role)
      render Components::Kit::Button.new(variant: :outline, type: :submit, touch: true, disabled: disabled) { label }
    end
  end

  def collaborators_card
    render Components::Kit::Card.new(title: "Framework involvement") do |card|
      card.body do
        if @collaborator_rows.any?
          collaborator_table
        else
          p(class: "text-sm text-muted") do
            "No framework collaborator assignments yet."
          end
        end
        assignment_form_section if @frameworks.any?
      end
    end
  end

  NO_PERSON_TEXT = {
    waiting: TenantUser::NO_PERSON_YET,
    refused: "This account stood for someone who has left, so it can't sign in here. " \
             "Link it to someone here to let it back in.",
    ended: "This account stood for someone who was forgotten, so it can't be linked to anyone."
  }.freeze

  REFUSAL_TEXT = {
    AccountGrants::Aggregate::PersonLeft => "The person whose email this account signs in with has left, so it can't link to them.",
    AccountGrants::Aggregate::LinkTaken => "The person whose email this account signs in with already has an account here, so it can't link to them."
  }.freeze
  REFUSED = "This account can't link to anyone by the email it signs in with."

  def account_card
    render Components::Kit::Card.new(title: "Account") do |card|
      card.body do
        dl(class: "grid grid-cols-1 gap-3 text-sm sm:grid-cols-2") do
          account_detail("Email") { @tenant_user.user.email }
          account_detail("Signs in with") { @tenant_user.user.provider == "google_oauth2" ? "Google" : "Email and password" }
          account_detail("Person") { "None here yet" }
        end
      end
    end
  end

  def account_detail(term, &)
    div do
      dt(class: "text-muted") { term }
      dd(class: "mt-1 text-default break-words", &)
    end
  end

  def no_person_card
    render Components::Kit::Card.new(title: "Person") do |card|
      card.body do
        p(class: "text-sm text-muted") { no_person_text }
        link_form unless @no_person == :ended
        p(class: "mt-4 text-sm text-muted") { "Framework roles need a person, so this account can't hold any yet." }
      end
    end
  end

  def no_person_text
    return NO_PERSON_TEXT.fetch(:ended) if @no_person == :ended
    return REFUSAL_TEXT.fetch(@refusal.class, REFUSED) if @refusal

    NO_PERSON_TEXT.fetch(@no_person, TenantUser::NO_PERSON_YET)
  end

  def remove_card
    render Components::Kit::Card.new(title: "Remove account") do |card|
      card.body do
        p(class: "text-sm text-muted") do
          "Removing it ends this account here: it can't sign in, and its role, MCP access and notifications here go. " \
            "Its login stays for any other organisation."
        end
        form(action: tenant_user_path(@tenant_user), method: "post", class: "mt-4",
             data: { turbo_confirm: "Remove #{@tenant_user.user.email} from this organisation?" }) do
          input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
          input(type: "hidden", name: "_method", value: "delete")
          render Components::Kit::Button.new(variant: :outline, tone: :danger, type: :submit, touch: true,
                                             disabled: @last_admin) { "Remove account" }
        end
        p(class: "mt-2 text-sm text-muted") { "Make someone else an admin first: this is the only one." } if @last_admin
      end
    end
  end

  def link_form
    form(action: link_tenant_user_path(@tenant_user), method: "post", class: "mt-4 space-y-3") do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      render Views::Shared::PersonPicker.new(
        field_name: "person_ids[]",
        candidates_url: link_candidates_tenant_user_path(@tenant_user),
        frame_id: "link-candidates",
        label: "Link to a person",
        hint: "Anyone here who has no account yet.",
        placeholder: "Search people by name or email…"
      )
      render Components::Kit::Button.new(type: :submit, touch: true) { "Link account" }
    end
  end

  def refused?
    %i[refused ended].include?(@no_person)
  end

  def assignment_form_section
    div(class: "mt-6 pt-6 border-t border-default") do
      h4(class: "text-sm font-semibold text-default mb-3") do
        "Add a framework collaborator role"
      end
      render Views::Frameworks::Collaborators::AssignmentForm.new(
        form_url: tenant_user_collaborators_path(@tenant_user),
        scope_picker_url: collaborator_scope_picker_tenant_user_path(@tenant_user),
        framework: nil,
        frameworks: @frameworks,
        people: [],
        person_locked: true
      )
    end
  end

  def collaborator_table
    div(class: "overflow-x-auto") do
      table(class: "min-w-full divide-y divide-default") do
        thead(class: "bg-subtle") do
          tr do
            th_label "Framework"
            th_label "Role"
            th_label "Scope"
            th_label ""
          end
        end
        tbody(class: "divide-y divide-default") do
          @collaborator_rows.each { |row| collaborator_row(row) }
        end
      end
    end
  end

  def collaborator_row(row)
    tr do
      cell { row.framework_name }
      cell { render Components::Kit::Badge.new(row.role.humanize, variant: role_variant(row.role)) }
      cell { row.scope_label }
      cell(extra_classes: "text-right") { remove_collaborator_button(row) }
    end
  end

  def remove_collaborator_button(row)
    form_with_url(
      tenant_user_collaborator_path(@tenant_user, row.destroy_id),
      method: :delete
    ) do
      button(
        type: "submit",
        class: "text-sm text-danger hover:underline"
      ) { "Remove" }
    end
  end

  def role_variant(role)
    case role
    when "owner" then :primary
    when "editor" then :info
    when "viewer" then :default
    when "collaborator" then :info
    else :default
    end
  end

  def th_label(text)
    th(class: "px-4 py-3 text-left text-xs font-medium uppercase tracking-wider " \
              "text-muted") { text }
  end

  def cell(extra_classes: nil, &block)
    classes = "px-4 py-3 text-sm text-default"
    classes = "#{classes} #{extra_classes}" if extra_classes
    td(class: classes, &block)
  end

  def display_name
    @person&.name.presence || TenantUser.derive_person_name(@tenant_user.user.email)
  end

  # Phlex-friendly form_with that includes the CSRF token + method spoof.
  def form_with_url(url, method:)
    form(action: url, method: "post", class: "inline-block") do
      input(type: "hidden", name: "_method", value: method.to_s.upcase)
      input(type: "hidden", name: "authenticity_token",
            value: view_context.form_authenticity_token)
      yield
    end
  end
end
