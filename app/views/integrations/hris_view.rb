# frozen_string_literal: true

# HRIS integration management view.
#
# Four sections rendered as cards:
#  1. Configuration — provider, credential presence, sync enable flag,
#     level field, last sync timestamp, and a "Sync now" button.
#  2. Unmapped titles — HRIS titles no mapping covers, each with a "Map…"
#     action (#436). The sync skips these people without a word, so this
#     card is the only place the gap shows.
#  3. Role Mappings — every HrisRoleMapping with the resolved framework role;
#     each title can be edited or removed.
#  4. Imported People — every HRIS-managed Person with their resolved
#     mapping/assignment status (computed via {Integrations::HrisPersonRow}).
#
# Every mapping edit goes through one shared modal
# ({Views::Integrations::HrisMappingModal}), prefilled from its trigger.
#
class Views::Integrations::HrisView < Views::Base
  include Phlex::Rails::Helpers::FormAuthenticityToken
  include Views::Integrations::Concerns::SettingsFields

  SECONDARY_BUTTON_CLASSES = Components::Kit::Button.classes(variant: :outline, size: :sm, touch: true)
  # The People to review card names this many in each group, and counts the rest.
  PEOPLE_TO_REVIEW_SHOWN = 50

  CHIP_CLASSES = "inline-flex items-center rounded-sm text-xs " \
                 "bg-neutral-subtle text-muted"

  # @param hris_config [HrisConfig] what is saved; drives the status
  # @param hris_secrets_stored [Hash{String => Boolean}] which credentials are
  #   set — see {HrisCredentials#stored}
  # @param form_config [HrisConfig, nil] what the form shows; defaults to
  #   +hris_config+, differs after a rejected save
  # @param can_edit_connection [Boolean]
  # @param errors [Array<String>] validation messages from a failed save
  # @param person_rows [Array<Integrations::HrisPersonRow>]
  # @param person_units [OrgGraph::PersonUnits] the teams each row's person is in
  # @param role_mapping_rows [Array<Hash>] each entry: { mapping:, role:, status_label:, status_variant: }
  # @param unmapped_titles [Array<Integrations::HrisTitleResolution::Title>]
  # @param people_rebuilding [Boolean] whether the people and titles are
  #   held back because the Org Graph's levels are being rebuilt
  # @param mapping_options [Hash] roles, level ordinals by role code, HRIS
  #   titles, and whether a level column is configured — see
  #   {Views::Integrations::HrisMappingModal}
  # @param sync_issues [Array<HrisSyncIssue::Row>]
  # @param first_sync_stopped [String, nil] {Tenant#hris_first_sync_stopped}
  # @param login_issues [Array<HrisSyncIssue::LoginRow>]
  # @param held_leavings [Array<HrisSyncIssue::HeldLeavingRow>]
  # @param leavings_held [HrisSyncIssue, nil] the absence brake's hold, while it stands
  # @param leavings_confirmation [HrisLeavingsConfirmation, nil] the pending confirmation of that hold
  # @param leavings_shortfall [HrisLeavingsConfirmation, nil] the latest confirmation a sync couldn't write in full
  # @param unwritten_leavings [Array<HrisSyncIssue::UnwrittenLeavingRow>] the people whose leaving the last
  #   sync let through and couldn't write
  # @param can_confirm_leavings [Boolean] whether the viewer may confirm it
  # @param refused_fields [Array<HrisSyncIssue::RefusedRow>]
  # @param can_edit_mappings [Boolean]
  # @param hris_connected [Boolean] whether the level field picker can read the HRIS
  # @param people_to_review [Array<Integrations::HrisPeopleToReview::Group>]
  # @param user [User, nil]
  # @param current_tenant [Tenant, nil]
  # @param tenants [Array<Tenant>]
  def initialize(hris_config:, hris_secrets_stored:, person_rows:, person_units:, role_mapping_rows:,
                 form_config: nil, can_edit_connection: false, errors: [],
                 unmapped_titles: [], sync_issues: [], first_sync_stopped: nil, login_issues: [], held_leavings: [], leavings_held: nil,
                 leavings_confirmation: nil, leavings_shortfall: nil, unwritten_leavings: [], can_confirm_leavings: false, mapping_options: {},
                 can_edit_mappings: false, refused_fields: [], hris_connected: false, people_to_review: [], people_rebuilding: false, user: nil, current_tenant: nil, tenants: [])
    @hris_config = hris_config
    @hris_secrets_stored = hris_secrets_stored
    @form_config = form_config || hris_config
    @can_edit_connection = can_edit_connection
    @errors = errors
    @person_rows = person_rows
    @person_units = person_units
    @role_mapping_rows = role_mapping_rows
    @unmapped_titles = unmapped_titles
    @sync_issues = sync_issues
    @first_sync_stopped = first_sync_stopped
    @login_issues = login_issues
    @held_leavings = held_leavings
    @leavings_held = leavings_held
    @leavings_confirmation = leavings_confirmation
    @leavings_shortfall = leavings_shortfall
    @unwritten_leavings = unwritten_leavings
    @can_confirm_leavings = can_confirm_leavings
    @refused_fields = refused_fields
    @mapping_options = mapping_options
    @can_edit_mappings = can_edit_mappings
    @hris_connected = hris_connected
    @people_to_review = people_to_review
    @people_rebuilding = people_rebuilding
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  def view_template
    render Components::Shell::TenantAdminLayout.new(
      active_section: :integrations,
      user: @user, current_tenant: @current_tenant, tenants: @tenants
    ) do
      div(class: "max-w-6xl mx-auto space-y-10",
          data: { controller: "modal", action: "keydown.esc@window->modal#escape" }) do
        page_header
        first_sync_stopped_alert
        leavings_held_alert
        configuration_section
        connection_settings_section if @can_edit_connection
        sync_issues_section
        refused_fields_section
        login_issues_section
        held_leavings_section
        @people_to_review.each { people_to_review_section(it) }
        unmapped_titles_section
        role_mappings_section
        people_section
        render Views::Integrations::HrisMappingModal.new(**@mapping_options) if @can_edit_mappings
      end
    end
  end

  private

  # ── Header ──

  def page_header
    div(class: "mb-6") do
      a(
        href: tenant_integrations_path,
        class: "text-sm text-muted hover:text-default transition-colors"
      ) { plain "\u2190 Back to Integrations" }

      div(class: "mt-2 flex items-center gap-3") do
        h1(class: "text-2xl font-bold text-default") { "HRIS Integration" }
        render Components::Kit::Badge.new(provider_label, variant: :info)
      end
      p(class: "mt-1 text-sm text-muted") do
        plain "Sync employee data from your HRIS to keep people, roles, and levels up to date."
      end
    end
  end

  # ── First sync ──

  RUNBOOK = "https://github.com/espaliahq/espalia/blob/main/docs/runbooks/org-graph-people-cutover.md"

  FIRST_SYNC_STOP_ALERTS = {
    "refused" => { tone: :danger, title: "The first sync wrote nothing", anchor: "when-the-first-hris-sync-refuses" },
    "waited" => { tone: :warning, title: "The first sync stopped waiting", anchor: "when-the-first-hris-sync-waits" },
    "key_refused" => { tone: :danger, title: "The first sync's key was refused", anchor: "when-the-first-hris-sync-fails" },
    "failed" => { tone: :danger, title: "The first sync failed", anchor: "when-the-first-hris-sync-fails" }
  }.freeze

  def first_sync_stopped_alert
    return unless @first_sync_stopped

    stop = FIRST_SYNC_STOP_ALERTS.fetch(@first_sync_stopped)
    render Components::Kit::Alert.new(tone: stop[:tone], id: "first-sync-stopped", title: stop[:title]) do |alert|
      alert.action { a(href: "#{RUNBOOK}##{stop[:anchor]}", class: "underline") { "Read the runbook" } }
      plain send(:"first_sync_#{@first_sync_stopped}_text")
    end
  end

  def leavings_held_alert
    return unless @leavings_held

    title = @leavings_held.shortfall_of ? "Some leavings are still held" : "Leavings are being held back"
    render(Components::Kit::Alert.new(tone: :warning, id: "leavings-held", title:)) do |alert|
      plain @leavings_held.leavings_held_message
      p(class: "mt-2") { leavings_shortfall_text } if @leavings_shortfall
      unwritten_leavings_text if @unwritten_leavings.any?
      if @leavings_confirmation
        p(class: "mt-2") { leavings_confirmed_text }
      elsif @can_confirm_leavings && @leavings_held.confirmable? && !sync_refusal
        alert.action { confirm_leavings_dialog }
      end
    end
  end

  def held_would_leave = @leavings_held.counts["would_leave"]

  def people_count(count) = "#{count} #{count == 1 ? 'person' : 'people'}"

  def leavings_confirmed_text
    on = @current_tenant.today(at: @leavings_confirmation.confirmed_at).strftime("%-d %b %Y")
    "#{@leavings_confirmation.confirmed_by[:name]} confirmed these leavings on #{on}. " \
      "The next sync marks the #{people_count(held_would_leave)} as left " \
      "if #{HrisConfig.provider_label(@leavings_confirmation.provider)} still shows the same people."
  end

  def unwritten_leavings_text
    count = @unwritten_leavings.size
    p(class: "mt-2") do
      plain "A sync couldn't mark #{people_count(count)} as left, so this notice stays until a sync does:"
    end
    ul(id: "unwritten-leavings", class: "mt-1 list-disc pl-5") do
      @unwritten_leavings.each { |row| li(data: { unwritten_leaving: row.person.id }) { row.person.name } }
    end
  end

  def leavings_shortfall_text
    on = @current_tenant.today(at: @leavings_shortfall.settled_at).strftime("%-d %b %Y")
    confirmed = @leavings_shortfall.counts["would_leave"]
    "The sync on #{on} marked #{@leavings_shortfall.settled_counts['would_leave']} of the #{confirmed} confirmed " \
      "#{confirmed == 1 ? 'person' : 'people'} as left."
  end

  def confirm_leavings_dialog
    render Components::Kit::Modal.new(id: "confirm-leavings", title: "Let these leavings through?") do |modal|
      render Components::Kit::Button.new(variant: :outline, tone: :danger, size: :sm, touch: true,
                                         data: { action: "modal#open" }) { "Let these leavings through" }
      modal.body do
        div(class: "space-y-4 text-sm text-default") do
          p do
            plain "#{people_count(held_would_leave)} will be marked as left. They lose sign-in and MCP access, are " \
                  "withdrawn from cycles and unassigned from frameworks, and their team memberships end."
          end
          p do
            plain "If the HRIS later shows them employed, they come back without their teams. They rejoin an " \
                  "open cycle only in the framework their job title maps to."
          end
          p(class: "text-muted") { "A sync starts as soon as you confirm." }
          confirm_leavings_buttons
        end
      end
    end
  end

  def confirm_leavings_buttons
    div(class: "flex flex-wrap justify-end gap-3") do
      render Components::Kit::Button.new(variant: :outline, data: { action: "modal#close" }) { "Cancel" }
      form(action: tenant_hris_leavings_confirmation_path, method: "post", class: "contents") do
        input(type: "hidden", name: "authenticity_token", value: form_authenticity_token)
        confirm_leavings_values.each do |key, value|
          input(type: "hidden", name: "hris_leavings_confirmation[#{key}]", value:)
        end
        render Components::Kit::Button.new(variant: :solid, tone: :danger, type: :submit) do
          "Mark #{people_count(held_would_leave)} as left"
        end
      end
    end
  end

  # What binds the confirmation to the hold the admin read.
  def confirm_leavings_values
    { hold_id: @leavings_held.id, first_seen_on: @leavings_held.first_seen_on.iso8601, held_version: @leavings_held.held_version,
      **@leavings_held.counts.slice(*HrisSyncIssue::HELD_COUNTS) }
  end

  def first_sync_refused_text
    "On #{first_sync_stopped_on}, before adding anyone from #{provider_label}, the sync tried to move the people " \
      "already in this workspace onto the Org Graph. That step refused, so the sync stopped and wrote nothing. " \
      "Every sync will stop the same way until someone follows the runbook."
  end

  def first_sync_waited_text
    "On #{first_sync_stopped_on}, the first sync gave up after trying for about an hour. Another job was working on this " \
      "workspace's people, or the Org Graph was being rebuilt. Press Sync now to try again."
  end

  def first_sync_failed_text
    "On #{first_sync_stopped_on}, the first sync stopped on an error before adding anyone from #{provider_label}. " \
      "Press Sync now to try again. If it fails again, ask whoever runs Espalia to check the sync's logs."
  end

  def first_sync_key_refused_text
    "On #{first_sync_stopped_on}, #{provider_label} refused the service user id and API token, so the first sync " \
      "added no one. Check both, save them again below, then press Sync now."
  end

  def first_sync_stopped_on
    stopped_at = @hris_config.first_sync_stopped_at
    return "its last run" unless stopped_at

    (@current_tenant ? @current_tenant.today(at: stopped_at) : stopped_at.to_date).strftime("%-d %b %Y")
  end

  # ── Configuration ──

  def configuration_section
    div do
      render Components::Kit::SectionHeading.new(
        "Configuration",
        subtitle: "What this workspace uses today"
      )

      sync_refused_notice
      render Components::Kit::Card.new do |card|
        card.body do
          render Components::Kit::DescriptionList.new(items: configuration_items, columns: 3)
          sync_form
        end
      end
    end
  end

  def configuration_items
    [
      { term: "Provider", detail: provider_label },
      { term: "Sync enabled", detail: yes_no(@hris_config.sync_enabled?) },
      { term: "Last synced", detail: last_synced_label },
      { term: "Credentials", detail: yes_no(@hris_secrets_stored["service_user_id"] && @hris_secrets_stored["api_token"]) },
      { term: "Level field", detail: @hris_config.level_field_id.presence || "\u2014" },
      { term: "Webhook secret", detail: yes_no(@hris_secrets_stored["webhook_secret"]) }
    ]
  end

  def sync_form
    div(class: "mt-6 pt-6 border-t border-default") do
      form(
        action: sync_tenant_integration_path("hris"),
        method: "post",
        class: "flex items-center gap-4"
      ) do
        input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)

        render Components::Kit::Button.new(tone: :brand, type: :submit, touch: true, disabled: !sync_ready? || sync_refusal.present?) { "Sync now" }

        unless sync_ready?
          p(class: "text-xs text-muted") do
            plain "Configure provider, credentials, and enable sync to trigger an on-demand sync."
          end
        end
      end
    end
  end

  # ── Connection settings ──

  def connection_settings_section
    div do
      render Components::Kit::SectionHeading.new(
        "Connection settings",
        subtitle: "A stored credential is never shown. Leave a field blank to keep it."
      )

      render Components::Kit::Card.new do |card|
        card.body do
          error_summary(title: "The connection could not be saved.")
          form(action: tenant_hris_connection_path, method: "post", class: "space-y-6") do
            input(type: "hidden", name: "authenticity_token", value: form_authenticity_token)
            input(type: "hidden", name: "_method", value: "patch")

            provider_field
            secret_field(:service_user_id, "Service user id", stored: @hris_secrets_stored["service_user_id"],
                         empty_placeholder: "Paste the value from the HRIS",
                         hint: "The HRIS service account the sync authenticates as.")
            secret_field(:api_token, "API token", stored: @hris_secrets_stored["api_token"],
                         empty_placeholder: "Paste the value from the HRIS",
                         hint: "Stored encrypted and only ever sent to the HRIS. It is never shown again.")
            secret_field(:webhook_secret, "Webhook secret", stored: @hris_secrets_stored["webhook_secret"],
                         empty_placeholder: "Paste the value from the HRIS",
                         hint: "Verifies inbound HRIS webhooks. Only needed when the HRIS sends them.")
            level_field
            switch_field(:sync_enabled, "Sync enabled", @form_config.sync_enabled?,
                         hint: "While on, the recurring sync imports people, roles and levels from the HRIS.")
            confirmation_voided_note if @leavings_confirmation

            div(class: "flex justify-end") do
              render Components::Kit::Button.new(tone: :brand, type: :submit, touch: true) { "Save connection" }
            end
          end
          disconnect_action if @hris_secrets_stored.values.any?
        end
      end
    end
  end

  def confirmation_voided_note
    render Components::Kit::Alert.new(tone: :warning, id: "connection-voids-confirmation") do
      "The held leavings are confirmed for the next sync. Saving another provider or service user id voids that " \
        "confirmation, and you confirm again after the next sync. A new API token keeps it."
    end
  end

  def disconnect_action
    danger_action(
      modal_id: "hris-disconnect-modal", title: "Disconnect HRIS",
      button_label: "Disconnect…", confirm_label: "Disconnect HRIS",
      action_path: tenant_hris_connection_path,
      description: "Removes the stored credentials and turns the sync off. Role mappings are kept."
    ) do
      p do
        plain "The stored credentials are removed and the sync stops. " \
              "The provider, role mappings and level column stay, so a reconnect only needs new credentials. " \
              "The people the HRIS supplied stay as they are, nobody is marked as left, and this page lists them for review."
      end
    end
  end

  # The frame is asked for the value in the form, not the stored one, so a
  # rejected save keeps the field the admin chose.
  def level_field
    current = @form_config.level_field_id
    if @hris_connected
      render Views::Integrations::HrisLevelFieldFrame.new(
        current:, src: tenant_hris_level_field_path(current: current.to_s)
      )
    else
      render Views::Integrations::HrisLevelFieldFrame.new(
        current:, problem: Views::Integrations::HrisLevelFieldFrame::NOT_CONNECTED
      )
    end
  end

  def provider_field
    select_field(:provider, "Provider") do
      option(value: "", selected: @form_config.provider.blank?) { "Not configured" }
      HrisConfig::PROVIDER_LABELS.each do |value, label_text|
        option(value: value, selected: value == @form_config.provider) { label_text }
      end
    end
  end

  def field_prefix = "hris_connection"

  # ── Unmapped titles ──

  def sync_issues_section
    return if @sync_issues.empty?

    div(id: "sync-issues") do
      render Components::Kit::SectionHeading.new(
        "Sync issues",
        subtitle: "Units the HRIS places inside a unit's own structure. That structure's types aren't the " \
                  "HRIS's to use, so the sync leaves each unit where it was until the HRIS moves it back."
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          div(class: "overflow-x-auto") do
            table(class: "min-w-full text-sm") do
              thead(class: "bg-subtle") do
                tr do
                  th_cell("Unit")
                  th_cell("HRIS parent")
                  th_cell("Structure of")
                  th_cell("First seen", hide_below_sm: true)
                  th_cell("Last seen")
                end
              end
              tbody(class: "divide-y divide-default") do
                @sync_issues.each { |row| sync_issue_row(row) }
              end
            end
          end
        end
      end
    end
  end

  def sync_issue_row(row)
    tr(data: { sync_issue: row.issue.unit_id }) do
      td_cell { span(class: "font-medium") { unit_name(row.unit) } }
      td_cell { unit_name(row.parent) }
      td_cell { unit_name(row.structure_unit) }
      td_cell(hide_below_sm: true) { row.issue.first_seen_on.strftime("%-d %b %Y") }
      td_cell { row.issue.last_seen_on.strftime("%-d %b %Y") }
    end
  end

  def unit_name(unit) = unit ? unit.name : "A unit no longer held"

  def refused_fields_section
    return if @refused_fields.empty?

    div(id: "refused-fields") do
      render Components::Kit::SectionHeading.new(
        "Fields the sync leaves out",
        subtitle: "Fields chosen for a level or a fact that aren't a work field of a list or text type, or that the HRIS " \
                  "no longer lists. The sync doesn't ask the HRIS for them, so each level or fact stays as it " \
                  "was until the HRIS lists its field as a work field of a list or text type, or someone chooses one that is."
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          div(class: "overflow-x-auto") do
            table(class: "min-w-full text-sm") do
              thead(class: "bg-subtle") do
                tr do
                  th_cell("Setting")
                  th_cell("HRIS field")
                  th_cell("First seen", hide_below_sm: true)
                  th_cell("Last seen")
                end
              end
              tbody(class: "divide-y divide-default") do
                @refused_fields.each { |row| refused_field_row(row) }
              end
            end
          end
        end
      end
    end
  end

  def refused_field_row(row)
    issue = row.issue
    tr(data: { refused_field: issue.setting }) do
      td_cell { span(class: "font-medium") { row.setting_name } }
      td_cell do
        plain(issue.field_label || "No longer listed")
        span(class: "block font-mono text-xs text-muted break-all") { issue.field_id }
      end
      td_cell(hide_below_sm: true) { issue.first_seen_on.strftime("%-d %b %Y") }
      td_cell { issue.last_seen_on.strftime("%-d %b %Y") }
    end
  end

  def login_issues_section
    return if @login_issues.empty?

    div(id: "login-issues") do
      render Components::Kit::SectionHeading.new(
        "Sign-ins to settle",
        subtitle: "People whose address changed when their login couldn't change with it. Until your platform " \
                  "operator settles each one, that login can't sign in by its address."
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          div(class: "overflow-x-auto") do
            table(class: "min-w-full text-sm") do
              thead(class: "bg-subtle") do
                tr do
                  th_cell("Person")
                  th_cell("First seen", hide_below_sm: true)
                  th_cell("Last seen")
                end
              end
              tbody(class: "divide-y divide-default") do
                @login_issues.each { |row| login_issue_row(row) }
              end
            end
          end
        end
      end
    end
  end

  def login_issue_row(row)
    tr(data: { login_issue: row.issue.person_id }) do
      td_cell { span(class: "font-medium") { row.person.name } }
      td_cell(hide_below_sm: true) { row.issue.first_seen_on.strftime("%-d %b %Y") }
      td_cell { row.issue.last_seen_on.strftime("%-d %b %Y") }
    end
  end

  def held_leavings_section
    return if @held_leavings.empty?

    div(id: "held-leavings") do
      render Components::Kit::SectionHeading.new(
        "Leaving dates held",
        subtitle: "The HRIS gives these people a leaving date before their latest return or the start that " \
                  "followed it, so the Org Graph keeps a later one, or inside a return an earlier leaving " \
                  "withdrew, so it keeps that earlier one. Their retention period counts from the Org " \
                  "Graph's date. Each row clears once a sync no longer holds the HRIS's date back."
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          div(class: "overflow-x-auto") do
            table(class: "min-w-full text-sm") do
              thead(class: "bg-subtle") do
                tr do
                  th_cell("Person")
                  th_cell("HRIS date")
                  th_cell("Org Graph date")
                  th_cell("First seen", hide_below_sm: true)
                  th_cell("Last seen", hide_below_sm: true)
                end
              end
              tbody(class: "divide-y divide-default") do
                @held_leavings.each { |row| held_leaving_row(row) }
              end
            end
          end
        end
      end
    end
  end

  def held_leaving_row(row)
    issue = row.issue
    tr(data: { held_leaving: issue.person_id }) do
      td_cell { span(class: "font-medium") { row.person.name } }
      td_cell { issue.hris_left_on.strftime("%-d %b %Y") }
      td_cell { issue.held_left_on.strftime("%-d %b %Y") }
      td_cell(hide_below_sm: true) { issue.first_seen_on.strftime("%-d %b %Y") }
      td_cell(hide_below_sm: true) { issue.last_seen_on.strftime("%-d %b %Y") }
    end
  end

  def people_to_review_section(group)
    provider = HrisConfig.provider_label(group.provider)
    div(id: "people-to-review-#{group.provider}") do
      render Components::Kit::SectionHeading.new(
        "People from #{provider} to review",
        subtitle: "#{provider} is no longer connected, so it no longer updates these #{people_count(group.count)}, and " \
                  "nobody was marked as left. Each leaves this list once they leave, are forgotten, or #{provider} is connected again."
      )

      render Components::Kit::Card.new do |card|
        card.body do
          held_facts_note(provider, group.held_facts)
          ul(class: "mt-4 divide-y divide-default text-sm") do
            group.people.each do |person|
              li(class: "py-2", data: { person_to_review: person.id }) do
                a(href: tenant_org_person_path(person.id), class: "font-medium text-link hover:text-link-hover underline") { person.name }
              end
            end
          end
          more = group.count - group.people.size
          p(class: "mt-2 text-sm text-muted") { "And #{more} more #{more == 1 ? 'person' : 'people'}." } if more.positive?
        end
      end
    end
  end

  def held_facts_note(provider, facts)
    p(class: "text-sm text-muted") do
      if facts.empty?
        plain "Espalia holds their person facts now, so you can change those by hand. A team place #{provider} gave " \
              "them stays #{provider}'s: moving someone out of that team is refused until you hand the team's level " \
              "back to Espalia in "
        a(href: tenant_org_graph_settings_path, class: "text-link hover:text-link-hover underline") { "Org Graph settings" }
      else
        refused = facts.include?("employment_status") ? "a leaving or a move out of such a team" : "a move out of such a team"
        plain "#{provider} still supplies their #{facts.map { held_fact_label(it) }.to_sentence}, and any team place " \
              "it gave them. A change to those by hand, #{refused} included, is refused until you hand the fact, " \
              "or the team's level, back to Espalia in "
        a(href: tenant_org_graph_settings_path(anchor: "org-graph-sources"), class: "text-link hover:text-link-hover underline") do
          "Org Graph settings"
        end
      end
      plain "."
    end
  end

  def held_fact_label(fact) = Views::Tenant::OrgGraph::Settings::FactLabels::LABELS.fetch(fact).downcase

  def unmapped_titles_section
    return titles_rebuilding if @people_rebuilding
    return if @unmapped_titles.empty?

    div(id: "unmapped-titles") do
      render Components::Kit::SectionHeading.new(
        "Unmapped titles",
        subtitle: "#{@unmapped_titles.size} HRIS #{'title'.pluralize(@unmapped_titles.size)} " \
                  "no mapping covers. The sync skips the people holding them."
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          div(class: "overflow-x-auto") do
            table(class: "min-w-full text-sm") do
              thead(class: "bg-subtle") do
                tr do
                  th_cell("HRIS title")
                  th_cell("People")
                  th_cell("Level")
                  th_cell("Needs attention", hide_below_sm: true)
                  th_cell("Action", sr_only: true, hide_below_sm: true) if @can_edit_mappings
                end
              end
              tbody(class: "divide-y divide-default") do
                @unmapped_titles.each { |entry| unmapped_title_row(entry) }
              end
            end
          end
        end
      end
    end
  end

  def unmapped_title_row(entry)
    tr(data: { unmapped_title: entry.title }) do
      # Below `sm` the note and the action move under the title: off to the
      # right of a scrolled table, nobody on a phone would find them.
      td_cell do
        span(class: "font-medium") { entry.title }
        div(class: "sm:hidden mt-1 space-y-2") do
          stale_note(entry, placeholder: false)
          map_button(entry)
        end
      end
      td_cell { span(title: entry.rows.map { |row| row.person.name }.join(", ")) { entry.people_count.to_s } }
      td_cell { entry.hris_levels.any? ? entry.hris_levels.map { |l| "L#{l}" }.join(", ") : "\u2014" }
      td_cell(hide_below_sm: true) { stale_note(entry) }
      td_cell(hide_below_sm: true) { map_button(entry) } if @can_edit_mappings
    end
  end

  def map_button(entry)
    return unless @can_edit_mappings

    mapping_trigger("Map\u2026", title: entry.title,
      aria_label: "Map #{entry.title} to a role", classes: SECONDARY_BUTTON_CLASSES)
  end

  # The people the sync leaves on an assignment an earlier title gave them —
  # the reason this card exists.
  def stale_note(entry, placeholder: true)
    stale = entry.rows.select(&:stale_assignment?)
    if stale.empty?
      span(class: "text-subtle") { "\u2014" } if placeholder
      return
    end

    ul(class: "space-y-0.5") do
      stale.each do |row|
        li(class: "text-warning") do
          plain "#{row.person.name} is still on #{row.assigned_label} from an earlier title"
        end
      end
    end
  end

  # ── Role Mappings ──

  def role_mappings_section
    div do
      div(class: "flex items-end justify-between gap-4") do
        render Components::Kit::SectionHeading.new(
          "Role Mappings",
          subtitle: "How HRIS job titles are translated into framework roles and levels"
        )
        if @can_edit_mappings
          div(class: "mb-4 shrink-0") do
            mapping_trigger("Add mapping", title: "", aria_label: nil,
              classes: SECONDARY_BUTTON_CLASSES)
          end
        end
      end

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          if @role_mapping_rows.empty?
            empty_state("No role mappings configured.")
          else
            role_mappings_table
          end
        end
      end
    end
  end

  def role_mappings_table
    div(class: "overflow-x-auto") do
      table(class: "min-w-full text-sm") do
        thead(class: "bg-subtle") do
          tr do
            th_cell("HRIS titles")
            th_cell("Framework role")
            th_cell("Level")
            th_cell("Status")
          end
        end
        tbody(class: "divide-y divide-default") do
          @role_mapping_rows.each { |row| role_mapping_row(row) }
        end
      end
    end
  end

  def role_mapping_row(row)
    tr do
      td_cell { titles_list(row[:mapping]) }
      td_cell { framework_role_cell(row) }
      td_cell { level_ordinal_cell(row[:mapping]) }
      td_cell { render Components::Kit::Badge.new(row[:status_label], variant: row[:status_variant]) }
    end
  end

  def titles_list(mapping)
    div(class: "flex flex-wrap gap-1") do
      Array(mapping.hris_titles).each do |title|
        if @can_edit_mappings
          editable_chip(title, mapping)
        else
          span(class: "#{CHIP_CLASSES} px-2 py-0.5") { title }
        end
      end
    end
  end

  # The chip opens the mapping modal for its title; the × removes it.
  def editable_chip(title, mapping)
    span(class: CHIP_CLASSES, data: { mapped_title: title }) do
      mapping_trigger(title, title: title, role: mapping.framework_role_code, level: mapping.level_ordinal,
        aria_label: "Edit mapping for #{title}",
        classes: "px-2 py-0.5 rounded-l-sm hover:bg-neutral-muted cursor-pointer " \
               "focus-visible:outline-hidden focus-visible:ring-2 focus-visible:ring-focus")
      form(action: tenant_hris_title_mapping_path, method: "post", class: "contents") do
        input(type: "hidden", name: "_method", value: "delete")
        input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
        input(type: "hidden", name: "hris_title_mapping[title]", value: title)
        button(
          type: "submit",
          aria: { label: "Remove mapping for #{title}" },
          class: "px-1.5 py-0.5 rounded-r-sm text-muted hover:text-danger hover:bg-neutral-muted cursor-pointer " \
                 "focus-visible:outline-hidden focus-visible:ring-2 focus-visible:ring-focus"
        ) { "\u00D7" }
      end
    end
  end

  # A button that opens the shared mapping modal, prefilled from its dataset.
  # A blank `title` is "Add mapping"; any other title is locked, since editing
  # a mapping moves that title rather than renaming it.
  def mapping_trigger(label, title:, classes:, aria_label:, role: nil, level: nil)
    button(
      type: "button",
      class: classes,
      aria: { label: aria_label }.compact,
      data: {
        action: "click->modal#open",
        modal_target_id: Views::Integrations::HrisMappingModal::ID,
        hris_mapping_title: title,
        hris_mapping_role: role.to_s,
        hris_mapping_level: level.to_s
      }
    ) { label }
  end

  def framework_role_cell(row)
    if row[:role]
      span(class: "font-mono text-default") { row[:mapping].framework_role_code }
      span(class: "ml-2 text-muted") { row[:role].name }
    else
      span(class: "font-mono text-default") { row[:mapping].framework_role_code }
    end
  end

  def level_ordinal_cell(mapping)
    if mapping.level_ordinal
      span(class: "font-mono") { "L#{mapping.level_ordinal}" }
    else
      span(class: "text-xs text-muted") { "from each person’s level" }
    end
  end

  # ── People ──

  PEOPLE_REBUILDING = "People and their titles aren't shown: the Org Graph is being rebuilt. Try again in a minute."
  TITLES_REBUILDING = "Unmapped titles aren't shown: the Org Graph is being rebuilt. Try again in a minute."

  def people_section
    return people_rebuilding if @people_rebuilding

    div do
      render Components::Kit::SectionHeading.new(
        "Imported People",
        subtitle: "#{@person_rows.size} #{'person'.pluralize(@person_rows.size)} synced from HRIS"
      )

      render Components::Kit::Card.new(variant: :flush) do |card|
        card.body do
          if @person_rows.empty?
            empty_state("No people have been imported from the HRIS yet.")
          else
            people_table
          end
        end
      end
    end
  end

  def titles_rebuilding
    div(id: "unmapped-titles") do
      render Components::Kit::SectionHeading.new("Unmapped titles")
      render(Components::Kit::Alert.new(tone: :warning, role: "status", data: { titles_rebuilding: true })) { TITLES_REBUILDING }
    end
  end

  def people_rebuilding
    div do
      render Components::Kit::SectionHeading.new("Imported People")
      render(Components::Kit::Alert.new(tone: :warning, role: "status", data: { people_rebuilding: true })) { PEOPLE_REBUILDING }
    end
  end

  def people_table
    div(class: "overflow-x-auto") do
      table(class: "min-w-full text-sm") do
        thead(class: "bg-subtle") do
          tr do
            th_cell("Person")
            th_cell(@person_units.from_org_graph? ? "Teams" : "Department")
            th_cell("Job title")
            th_cell("Mapped role")
            th_cell("Assigned")
            th_cell("Manager")
            th_cell("Status")
          end
        end
        tbody(class: "divide-y divide-default") do
          @person_rows.each { |row| person_row(row) }
        end
      end
    end
  end

  def person_row(row)
    tr do
      td_cell { person_identity(row.person) }
      td_cell { @person_units[row.person.id].join(", ").presence || "\u2014" }
      td_cell { row.person.job_title.presence || "\u2014" }
      td_cell { mapped_role_cell(row) }
      td_cell { span(class: "font-mono") { row.assigned_label } }
      td_cell { row.person.manager&.name || "\u2014" }
      td_cell { render Components::Kit::Badge.new(row.status_label, variant: row.status_variant) }
    end
  end

  def person_identity(person)
    div do
      div(class: "font-medium text-default") { person.name }
      div(class: "text-xs text-muted") { person.email }
    end
  end

  def mapped_role_cell(row)
    if row.mapping
      span(class: "font-mono") { row.mapped_role_code }
    else
      span(class: "text-subtle") { "\u2014" }
    end
  end

  # ── Helpers ──

  def empty_state(text)
    div(class: "px-6 py-10 text-center text-sm text-muted") { text }
  end

  # `sr_only:` hides the label but keeps it for screen readers. The cell is
  # then `relative`, because an `sr-only` span is absolutely positioned: with
  # no positioned ancestor inside the table's scroller it escapes to the
  # document and widens the whole page on a phone.
  def th_cell(label, sr_only: false, hide_below_sm: false)
    th(
      scope: "col",
      class: [ "px-4 py-3 text-left text-xs font-semibold uppercase tracking-wide text-muted",
               ("relative" if sr_only), ("max-sm:hidden" if hide_below_sm) ].compact.join(" ")
    ) { sr_only ? span(class: "sr-only") { label } : label }
  end

  def td_cell(hide_below_sm: false, &block)
    td(class: [ "px-4 py-3 align-top text-default", ("max-sm:hidden" if hide_below_sm) ].compact.join(" "),
       &block)
  end

  def yes_no(value)
    value ? "Yes" : "No"
  end

  def provider_label
    HrisConfig.provider_label(@hris_config.provider)
  end

  def last_synced_label
    @hris_config.last_synced_at&.to_fs(:long) || "Never"
  end

  def sync_ready?
    @hris_config.configured?(@current_tenant)
  end

  def sync_refusal
    return @sync_refusal if defined?(@sync_refusal)

    @sync_refusal = (Hris::SyncRefused.for(@current_tenant) if @current_tenant && sync_ready?)
  end

  def sync_refused_notice
    return unless sync_refusal

    render Components::Kit::Alert.new(tone: :warning, title: "The HRIS sync is off", class: "mb-4", data: { sync_refused: true }) do
      plain Hris::SyncRefused::NOTICE
    end
  end
end
