# frozen_string_literal: true

# The person drawer (#132): someone's teams, their employment facts and the
# history of both. Teams the viewer may change carry their own forms, which
# post on their own and come back here; the date at the top applies to
# whichever is sent. Employment changes where it is held, except that an
# admin or editor can mark someone Espalia holds as left, or back ([#700](https://github.com/espaliahq/espalia/issues/700)).
# A membership or fact nobody has checked lately carries a stale flag (#142).
# A manager who isn't an admin or an editor sees only their report's teams,
# without allocations ([#632](https://github.com/espaliahq/espalia/issues/632)).
class Views::Tenant::OrgGraph::PersonDrawer < Views::Base
  include Phlex::Rails::Helpers::Routes
  include Views::Tenant::OrgGraph::KeepsComparison

  DATE_ID = "org-person-effective-on"
  ESPALIA = ::OrgGraph::StructureAggregate::ESPALIA

  # @param profile [OrgGraph::PersonProfile]
  # @param overview [OrgGraph::UnitsOverview] for unit depth in the choices
  # @param rights [OrgGraphPolicy::PersonRights]
  # @param confirmations [OrgGraphPolicy::Confirmations]
  # @param facts [Boolean] whether the viewer sees allocations, employment
  #   and history, as admins and editors do
  # @param effective_on [String] ISO date the forms send
  # @param close_href [String] where closing the drawer goes
  # @param unit_id [String, nil] the unit open behind the drawer
  # @param back [String, nil] "edit" when opened from the unit drawer
  # @param alert [String, nil] why the last change was refused
  def initialize(profile:, overview:, rights:, confirmations:, effective_on:, close_href:, facts:, unit_id: nil,
                 back: nil, alert: nil)
    @profile = profile
    @person = profile.person
    @overview = overview
    @rights = rights
    @confirmations = confirmations
    @facts = facts
    @effective_on = effective_on
    @close_href = close_href
    @unit_id = unit_id
    @back = back
    @alert = alert
  end

  def view_template
    render Views::Tenant::OrgGraph::Drawer.new(
      title: @person.name, subtitle:, close_href: @close_href
    ) do
      div(class: "space-y-6", data: { controller: "effective-date", action: "submit->effective-date#stamp" }) do
        if @alert
          render Components::Kit::Alert.new(tone: :danger, role: "alert", id: "org-person-alert") { @alert }
        end
        date_field if editable?
        teams
        if @facts
          employment
          history
        end
      end
    end
  end

  private

  def subtitle
    return "Forgotten. Their history stays; their name and details were erased." if @person.forgotten?
    return unless @facts

    facts = @profile.employment.index_by(&:fact)
    [ facts["title"]&.value, facts["employment"]&.value, facts["manager"]&.then { |f| "Reports to #{f.value}" } ]
      .compact.map { |part| "#{part}." }.join(" ").presence
  end

  def editable? = @rights.join? || @profile.memberships.any? { |membership| @rights.membership?(membership) }

  def date_field
    div do
      label(for: DATE_ID, class: "block text-sm font-medium text-default") { "Changes take effect" }
      p(id: "#{DATE_ID}-hint", class: "text-xs text-muted") { "Today unless you choose another day." }
      input(
        type: "date", id: DATE_ID, value: @effective_on, required: true,
        class: "#{Components::Kit::Field::INPUT} mt-1 sm:w-48",
        aria: { describedby: "#{DATE_ID}-hint" }, data: { effective_date_target: "date" }
      )
    end
  end

  # -- Teams -----------------------------------------------------------------

  def teams
    memberships = @profile.memberships
    section(aria: { labelledby: "org-person-teams" }, class: "space-y-3") do
      h3(id: "org-person-teams", class: "text-sm font-semibold text-default") { "Teams" }
      if memberships.empty?
        p(class: "text-sm text-muted") { "In no team." }
      else
        ul(class: "divide-y divide-subtle", aria: { label: "Teams of #{@person.name}" }) do
          memberships.each { |membership| team_row(membership) }
        end
      end
      join_form if @rights.join?
    end
  end

  def team_row(membership)
    unit = membership.unit
    li(id: "org-person-team-#{unit.id}", class: "space-y-2 py-3 text-sm") do
      div(class: "flex flex-wrap items-baseline gap-x-3 gap-y-0.5") do
        span(class: "font-medium text-default") { unit.name }
        span(class: "text-muted") { terms(membership) }
        unless membership.provider == ESPALIA
          render Components::Kit::Badge.new("From #{HrisConfig.provider_label(membership.provider)}", leading_icon: :lock)
        end
      end
      p(class: "text-xs text-muted") { team_note(membership) }
      stale_flag(@confirmations.membership(membership), "membership of #{unit.name}",
                 confirm: @confirmations.membership?(membership))
      team_actions(membership) if @rights.membership?(membership)
    end
  end

  def terms(membership)
    allocation = "#{(membership.allocation * 100).round}%" if membership.allocation && @facts
    [ membership.role, allocation ].compact_blank.join(" · ")
  end

  def team_note(membership)
    since = "Since #{day(membership.member_since)}." if membership.member_since
    change = @profile.last_change_to(membership.unit_id)
    set_by = "Set by #{change.actor.name} on #{day(Tenant.current!.day_then(change.learned_at))}." if change&.actor
    unless membership.provider == ESPALIA
      provider = HrisConfig.provider_label(membership.provider)
      held = "Change it in #{provider}, which confirms it every sync."
    end
    [ since, set_by, held ].compact.join(" ")
  end

  def team_actions(membership)
    unit = membership.unit
    destinations = @rights.destinations(membership)
    div(class: "flex flex-wrap items-center gap-2") do
      if destinations.any?
        drawer_form(tenant_org_person_membership_path(@person, unit.id), method: "patch", class: "flex flex-1 gap-2 min-w-48") do
          select_id = "org-person-move-#{unit.id}"
          label(for: select_id, class: "sr-only") { "Move from #{unit.name} to" }
          select(id: select_id, name: "unit_id", required: true, class: "#{Components::Kit::Field::SELECT} flex-1 min-w-0") do
            option(value: "", disabled: true, selected: true) { "Move to…" }
            destinations.each { |destination| unit_option(destination) }
          end
          submit("Move", variant: :outline, aria_label: "Move from #{unit.name}")
        end
      end
      drawer_form(tenant_org_person_membership_path(@person, unit.id), method: "delete") do
        submit("End", variant: :ghost, tone: :danger, aria_label: "End membership of #{unit.name}")
      end
    end
  end

  def join_form
    drawer_form(tenant_org_person_memberships_path(@person), class: "space-y-3") do
      div do
        label(for: "org-person-join", class: "block text-xs text-muted") { "Add to a team" }
        select(id: "org-person-join", name: "unit_id", required: true, class: "#{Components::Kit::Field::SELECT} mt-1 w-full") do
          option(value: "", disabled: true, selected: true) { "Choose a team…" }
          @rights.join_choices.each { |unit| unit_option(unit) }
        end
      end
      div(class: @facts ? "grid grid-cols-1 gap-3 sm:grid-cols-[1fr_8rem]" : "grid grid-cols-1 gap-3") do
        div do
          label(for: "org-person-role", class: "block text-xs text-muted") { "Role (optional)" }
          input(type: "text", id: "org-person-role", name: "role", class: "#{Components::Kit::Field::INPUT} mt-1")
        end
        allocation_field if @facts
      end
      submit("Add to team", variant: :outline)
    end
  end

  def allocation_field
    div do
      label(for: "org-person-allocation", class: "block text-xs text-muted") { "Allocation %" }
      input(type: "number", id: "org-person-allocation", name: "allocation", min: 1, max: 100, step: 1,
            inputmode: "numeric", placeholder: "100", class: "#{Components::Kit::Field::INPUT} mt-1")
    end
  end

  def unit_option(unit)
    depth = @overview.path_to(unit).size - 1
    option(value: unit.id) { "#{" " * depth}#{unit.name}" }
  end

  # -- Employment ------------------------------------------------------------

  def employment
    facts = @profile.employment
    section(aria: { labelledby: "org-person-employment" }, class: "space-y-3") do
      h3(id: "org-person-employment", class: "text-sm font-semibold text-default") { "Employment" }
      if facts.empty?
        p(class: "text-sm text-muted") { "No employment facts held." }
      else
        dl(class: "divide-y divide-subtle text-sm") do
          facts.each { |fact| employment_row(fact) }
        end
        p(class: "text-xs text-muted") { employment_note(facts) }
      end
      status_change if @rights.status?
      return_correction if @rights.return?
      start_correction if @rights.start_date?
    end
  end

  def status_change
    if !@rights.left?
      status_form(
        summary: "Mark as left…", field: :left_on, label: "Leaving date", submit: "Mark #{@person.name} as left",
        tone: :danger, method: "post",
        explanation: self.class.leaving_explanation(@person.name, pending: @profile.pending?)
      )
    else
      status_form(
        summary: "Mark as returned…", field: :returned_on, label: "Return date", submit: "Mark #{@person.name} as returned",
        tone: :brand, method: "delete", min: @rights.left_on,
        explanation: "#{@person.name} gets their access to Espalia back. Their teams and cycles don't come back: " \
                     "add them again by hand. A return on their leaving date is recorded for the next day, the " \
                     "day their leaving took effect, so it undoes the leaving."
      )
    end
  end

  # A return dated before the leaving it followed is below the form's minimum,
  # so the form opens on the first day after that leaving.
  def correctable_return_on
    followed = @rights.return_followed
    followed && @rights.returned_on < followed ? followed + 1 : @rights.returned_on
  end

  def return_correction
    status_form(
      summary: "Correct the return date…", field: :returned_on, label: "Return date", submit: "Correct #{@person.name}'s return",
      tone: :brand, method: "patch", path: tenant_org_person_return_path(@person), details_id: "org-person-return",
      input_id: "org-person-corrected-return", value: correctable_return_on, min: @rights.return_followed,
      read: { current_returned_on: @rights.returned_on },
      max: [ Tenant.today, @rights.returned_on ].max,
      explanation: "Moves the day they came back. It can't go before the leaving it followed" \
                   "#{" on #{day(@rights.return_followed)}" if @rights.return_followed}. A return on that leaving's day " \
                   "undoes the leaving and keeps their first start date. A later one comes after the leaving, so their " \
                   "time away runs from the leaving to that day, even when the return held now came first and " \
                   "cancelled it. A start date after the leaving moves with the return. To undo the leaving " \
                   "otherwise, change it back."
    )
  end

  def start_correction
    shown = @profile.employment.find { it.fact == "started" }&.since
    started_on = @rights.started_on || shown || Tenant.today
    status_form(
      summary: "Correct the start date…", field: :started_on, label: "Start date", submit: "Correct #{@person.name}'s start date",
      tone: :brand, method: "patch", path: tenant_org_person_start_date_path(@person), details_id: "org-person-start",
      value: started_on, max: ([ Tenant.today, @rights.started_on ].compact.max unless @rights.pending?), read: { current_started_on: @rights.started_on },
      explanation: @rights.pending? ? "Corrects the day #{@person.name} is due to start." : "Corrects the day #{@person.name} started."
    )
  end

  # What marking someone as left does, as the drawer and the leaving page say it.
  #
  # @param name [String]
  # @param pending [Boolean] whether they are a hire yet to start
  # @return [String]
  def self.leaving_explanation(name, pending:)
    "#{"#{name} hasn't started yet, so this marks them as left before starting. " if pending}" \
      "#{name} loses access to Espalia at once and leaves their teams and cycles. " \
      "They are forgotten once the retention period after their leaving date passes. Marking them as " \
      "returned gives back their access, but not their teams or cycles. Correcting the leaving date later " \
      "moves when they left their teams to match, as far as each team's own dates allow. A team end " \
      "someone set or changed by hand stays."
  end

  def status_form(summary:, field:, label:, submit:, tone:, method:, explanation:, min: nil, path: tenant_org_person_leaving_path(@person),
                  details_id: "org-person-status", input_id: "org-person-#{field.to_s.dasherize}", value: Tenant.today, max: Tenant.today,
                  read: {})
    id = input_id
    details(id: details_id, class: "rounded-md border border-subtle p-3 text-sm") do
      summary(class: "cursor-pointer font-medium text-link hover:text-link-hover") { summary }
      drawer_form(path, method:, class: "mt-3 space-y-3", data: { effective_date_skip: "" }) do
        p(id: "#{id}-hint", class: "text-muted") { explanation }
        read.each { |name, on| input(type: "hidden", name: name.to_s, value: on&.iso8601.to_s) }
        div do
          label(for: id, class: "block text-xs text-muted") { label }
          input(type: "date", id: id, name: field.to_s, value: value.iso8601, min: min&.iso8601, max: max&.iso8601, required: true,
                class: "#{Components::Kit::Field::INPUT} mt-1 sm:w-48", aria: { describedby: "#{id}-hint" })
        end
        submit(submit, tone:)
      end
    end
  end

  def employment_row(fact)
    div(class: "grid grid-cols-[7rem_1fr] gap-x-3 py-2") do
      dt(class: "text-muted") { fact.label }
      dd(class: "min-w-0") do
        p(class: "text-default") { fact.value }
        p(class: "text-xs text-muted") { "#{HrisConfig.provider_label(fact.provider)}, since #{day(fact.since)}" }
        stale_flag(@confirmations.employment(@person, fact.fact), fact.label.downcase, confirm: @confirmations.facts?(@person))
      end
    end
  end

  def employment_note(facts)
    hris = "An HRIS confirms the facts it holds every sync, so they never go stale." if facts.any? { |fact| fact.provider != ESPALIA }
    held = @rights.status? ? "Change the other facts where each is held." : "Read-only here. Change each fact where it is held."
    [ held, hris ].compact.join(" ")
  end

  # -- History ---------------------------------------------------------------

  def history
    changes = @profile.history
    section(aria: { labelledby: "org-person-history" }, class: "space-y-3") do
      h3(id: "org-person-history", class: "text-sm font-semibold text-default") { "History" }
      if changes.empty?
        p(class: "text-sm text-muted") { "Nothing recorded yet." }
      else
        ol(class: "divide-y divide-subtle text-sm", aria: { label: "History of #{@person.name}" }) do
          changes.each { |change| history_row(change) }
        end
        p(class: "text-xs text-muted") { "Each date is when the change took effect." }
      end
    end
  end

  def history_row(change)
    li(class: "grid grid-cols-[7rem_1fr] gap-x-3 py-2") do
      time(datetime: change.effective_on.iso8601, class: "text-muted") { day(change.effective_on) }
      div(class: "min-w-0") do
        p(class: "text-default") { change.summary }
        p(class: "text-xs text-muted") { origin(change) }
      end
    end
  end

  def origin(change)
    learned = "learned #{day(Tenant.current!.day_then(change.learned_at))}"
    by = change.actor ? "#{change.actor.name}, #{learned}" : learned.upcase_first
    "#{HrisConfig.provider_label(change.provider)}. #{by}"
  end

  # -- Shared ----------------------------------------------------------------

  def stale_flag(ages, subject, confirm:)
    render Views::Tenant::OrgGraph::StaleFlag.new(
      ages:, person: @person, subject:, confirm:, back_to: { unit: @unit_id, back: @back, effective_on: @effective_on }
    )
  end

  def day(date) = date.strftime("%-d %b %Y")

  def drawer_form(action, method: "post", **attrs, &block)
    form(action:, method: "post", **attrs) do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      input(type: "hidden", name: "_method", value: method) unless method == "post"
      input(type: "hidden", name: "effective_on", value: @effective_on)
      input(type: "hidden", name: "unit", value: @unit_id) if @unit_id
      input(type: "hidden", name: "back", value: @back) if @back
      comparison_fields
      block.call
    end
  end

  def submit(text, variant: :solid, tone: :brand, aria_label: nil)
    tone = :neutral if variant == :outline && tone == :brand
    render Components::Kit::Button.new(variant:, tone:, size: :sm, type: :submit, compact: true,
                                       aria_label:) { text }
  end
end
