# frozen_string_literal: true

# The unit drawer (#124): a unit's name, level, parent, owners and members,
# with a form for each change the viewer may make. Every form posts on its
# own and comes back here; the date at the top applies to whichever is sent.
class Views::Tenant::OrgGraph::UnitDrawer < Views::Base
  include Phlex::Rails::Helpers::Routes
  include Views::Tenant::OrgGraph::KeepsComparison
  include Views::Tenant::OrgGraph::Formatting
  include Phlex::Rails::Helpers::TurboFrameTag

  DATE_ID = "org-unit-effective-on"
  MOVE_FRAME_ID = "org-unit-move"
  # What a date change sends for a "None (at the top)" pick, whose value is empty.
  TOP = "top"

  # @param unit [OrgUnit]
  # @param overview [OrgGraph::UnitsOverview] opened at the unit
  # @param rights [OrgGraphPolicy::UnitRights]
  # @param confirmations [OrgGraphPolicy::Confirmations, nil] stale flags for the members (#142)
  # @param effective_on [String] ISO date the forms send
  # @param alert [String, nil] why the last change was refused
  # @param sync_issues [Array<HrisSyncIssue::Row>] what the HRIS sync couldn't do to the
  #   unit, given only to a viewer who may see the HRIS page
  # @param chosen [String, nil] the parent picked before the date changed, or {TOP}
  def initialize(unit:, overview:, rights:, effective_on:, alert: nil, confirmations: nil, sync_issues: [], chosen: nil)
    @chosen = chosen
    @sync_issues = sync_issues
    @confirmations = confirmations
    @unit = unit
    @overview = overview
    @rights = rights
    @effective_on = effective_on
    @alert = alert
  end

  def view_template
    render Views::Tenant::OrgGraph::Drawer.new(
      title: @unit.name,
      subtitle: subtitle,
      close_href: tenant_org_graph_path(unit: @unit.id, **compared)
    ) do
      div(class: "space-y-6", data: { controller: "effective-date", action: "submit->effective-date#stamp" }) do
        if @alert
          render Components::Kit::Alert.new(tone: :danger, role: "alert", id: "org-unit-alert") { @alert }
        end
        sync_issues
        date_field
        details
        owners
        members
        sub_units
        structure
        reshape
      end
    end
  end

  private

  def subtitle
    level = @overview.level_of(@unit)&.name
    held = "from #{provider_label(@unit)}" unless @unit.held_by_espalia?
    [ level, held ].compact.join(", ").upcase_first.presence
  end

  def date_field
    div do
      label(for: DATE_ID, class: "block text-sm font-medium text-default") { "Changes take effect" }
      p(id: "#{DATE_ID}-hint", class: "text-xs text-muted") { "Today unless you choose another day." }
      input(
        type: "date", id: DATE_ID, value: @effective_on, required: true,
        class: "#{Components::Kit::Field::INPUT} mt-1 sm:w-48",
        aria: { describedby: "#{DATE_ID}-hint" }, data: { effective_date_target: "date", action: "change->effective-date#reframe" }
      )
    end
  end

  # -- Name, level and parent ------------------------------------------------

  def details
    section(aria: { labelledby: "org-unit-details" }, class: "space-y-4") do
      h3(id: "org-unit-details", class: "text-sm font-semibold text-default") { "Details" }
      held_note unless @unit.held_by_espalia?
      @rights.rename? ? rename_form : fact("Name", @unit.name)
      @rights.change_type? ? type_form : fact(words("unit_type"), @overview.level_of(@unit)&.name || "None")
      move_frame
    end
  end

  def sync_issues
    return if @sync_issues.empty?

    section(id: "org-unit-sync-issues", aria: { labelledby: "org-unit-sync-issues-heading" }, class: "space-y-2") do
      h3(id: "org-unit-sync-issues-heading", class: "text-sm font-semibold text-default") { "Sync issue" }
      @sync_issues.each do |row|
        p(class: "text-sm text-muted") do
          plain "The HRIS places this unit under #{row.parent&.name || 'a unit no longer held'}, inside " \
                "#{row.structure_unit&.name || 'a unit'}'s own structure. The sync has left it where it is " \
                "since #{row.issue.first_seen_on.strftime('%-d %b %Y')}."
        end
      end
      a(href: tenant_integration_path("hris", anchor: "sync-issues"), class: "text-sm text-link underline") { "See every sync issue" }
    end
  end

  def held_note
    p(class: "flex items-center gap-1.5 text-sm text-muted") do
      icon(:lock, class: "size-4 shrink-0")
      plain "From #{provider_label(@unit)}: change its name and parent there."
    end
  end

  def fact(term, value)
    div do
      p(class: "text-xs text-muted") { term }
      p(class: "text-sm text-default") { value }
    end
  end

  def parent_name = @unit.parent&.name || "None (at the top)"

  def rename_form
    drawer_form(tenant_org_unit_path(@unit), method: "patch", class: "space-y-1") do
      label(for: "org-unit-name", class: "block text-xs text-muted") { "Name" }
      div(class: "flex gap-2") do
        input(type: "text", id: "org-unit-name", name: "org_unit[name]", value: @unit.name, required: true,
              class: "#{Components::Kit::Field::INPUT} flex-1 min-w-0")
        submit("Rename")
      end
    end
  end

  # Loads again when the date changes, as a past date can offer more parents,
  # for a viewer who may move the unit on some day. Its form still moves the whole page.
  def move_frame
    reload = { effective_date_target: "frame", url: edit_tenant_org_unit_path(@unit, **compared) } if @rights.rename?
    turbo_frame_tag(MOVE_FRAME_ID, target: "_top", data: reload || {}) do
      @rights.move?(@effective_on) ? move_form : fact("Parent", parent_name)
    end
  end

  def move_form
    drawer_form(tenant_org_unit_path(@unit), method: "patch", class: "space-y-1") do
      label(for: "org-unit-parent", class: "block text-xs text-muted") { "Parent" }
      div(class: "flex gap-2") do
        stays = !current_place_offered?
        chosen = chosen_parent_id
        select(id: "org-unit-parent", name: "org_unit[parent_id]", required: stays,
               class: "#{Components::Kit::Field::SELECT} flex-1 min-w-0") do
          current_place_option(selected: chosen.nil?) if stays
          option(value: "", selected: chosen == TOP || (chosen.nil? && @unit.parent_id.nil?)) { "None (at the top)" } if @rights.root_choice?
          @rights.parent_choices.each { |unit| unit_option(unit, selected: unit.id == (chosen || @unit.parent_id)) }
          conversion_choices(chosen)
          dated_choices(chosen)
        end
        submit("Move")
      end
    end
  end

  # A parent in another structure: choosing one leads to a step
  # that asks what each type becomes there.
  def conversion_choices(chosen)
    return if @rights.conversion_parent_choices.empty? && !@rights.root_conversion_choice?

    optgroup(label: "Into another structure, changing types") do
      option(value: "", selected: chosen == TOP) { "None (at the top)" } if @rights.root_conversion_choice?
      @rights.conversion_parent_choices.each { |unit| unit_option(unit, selected: unit.id == chosen) }
    end
  end

  # Parents whose structure stood declared on the drawer's date and stands
  # withdrawn today; choosing one leads to the step that asks for both days' types.
  def dated_choices(chosen)
    parents = @rights.dated_parent_choices(@effective_on)
    return if parents.empty?

    optgroup(label: "On #{Date.iso8601(@effective_on).strftime('%-d %b %Y')}, into a structure since withdrawn") do
      parents.each { |unit| unit_option(unit, selected: unit.id == chosen) }
    end
  end

  def type_form
    drawer_form(tenant_org_unit_path(@unit), method: "patch", class: "space-y-1") do
      label(for: "org-unit-type", class: "block text-xs text-muted") { words("unit_type") }
      div(class: "flex gap-2") do
        select(id: "org-unit-type", name: "org_unit[level_id]", class: "#{Components::Kit::Field::SELECT} flex-1 min-w-0") do
          @rights.type_choices.each { |kind| option(value: kind.id, selected: kind.id == @unit.level_id) { kind.name } }
        end
        submit(words("change_type"))
      end
    end
  end

  def words(key) = I18n.t("org_graph.#{key}")

  # The parent picked before the date changed, kept only while the new date
  # still offers it; otherwise the select starts again from where the unit is.
  def chosen_parent_id
    return if @chosen.blank?
    return (TOP if @rights.root_choice? || @rights.root_conversion_choice?) if @chosen == TOP

    offered = @rights.parent_choices + @rights.conversion_parent_choices + @rights.dated_parent_choices(@effective_on)
    @chosen if offered.any? { |unit| unit.id == @chosen }
  end

  def current_place_offered?
    @unit.parent_id.nil? ? @rights.root_choice? : @rights.parent_choices.any? { |unit| unit.id == @unit.parent_id }
  end

  # Without it the browser selects the first choice, and Move would send the unit somewhere nobody picked (#448).
  # As the select's first empty option it also makes `required` hold Move back until they choose.
  def current_place_option(selected:)
    place = @unit.parent_id.nil? ? "At the top" : @unit.parent.name
    option(value: "", disabled: true, selected:) { "#{place} (stays where it is)" }
  end

  def unit_option(unit, selected: false)
    depth = @overview.path_to(unit).size - 1
    option(value: unit.id, selected:) { "#{" " * depth}#{unit.name}" }
  end

  # -- Owners ----------------------------------------------------------------

  def owners
    section(aria: { labelledby: "org-unit-owners" }, class: "space-y-3") do
      h3(id: "org-unit-owners", class: "text-sm font-semibold text-default") { "Owners" }
      own = @unit.own_owners.order(:name).to_a
      if own.any?
        ul(class: "divide-y divide-subtle", aria: { label: "Owners of #{@unit.name}" }) do
          own.each { |person| owner_row(person) }
        end
      else
        inherited_owners
      end
      add_owner_form if @rights.owners?
    end
  end

  def inherited_owners
    inherited = @unit.owners.order(:name).to_a
    text = if inherited.any?
      "None of its own. #{inherited.map(&:name).to_sentence} #{inherited.one? ? 'owns' : 'own'} it from above."
    else
      "No one owns this unit yet."
    end
    p(class: "text-sm text-muted") { text }
  end

  def owner_row(person)
    li(class: "flex items-center gap-3 py-2 text-sm") do
      span(class: "flex-1 min-w-0 font-medium text-default") { person.name }
      if @rights.owners?
        drawer_form(tenant_org_unit_owner_path(@unit, person.id), method: "delete") do
          submit("Remove", variant: :ghost, tone: :danger, aria_label: "Remove #{person.name} as an owner")
        end
      end
    end
  end

  def add_owner_form
    drawer_form(tenant_org_unit_owners_path(@unit), class: "space-y-2") do
      picker(field: "person_ids[]", frame: "owner-candidates", label: "Add an owner")
      submit("Add owner", variant: :outline)
    end
  end

  # -- Members ---------------------------------------------------------------

  def members
    memberships = @overview.members_of(@unit)
    section(aria: { labelledby: "org-unit-members" }, class: "space-y-3") do
      h3(id: "org-unit-members", class: "text-sm font-semibold text-default") do
        plain "Members "
        span(class: "font-normal text-muted") { "(#{memberships.size})" }
      end
      if memberships.empty?
        p(class: "text-sm text-muted") { "No one here directly." }
      else
        ul(class: "divide-y divide-subtle", aria: { label: "Members of #{@unit.name}" }) do
          memberships.each { |membership| member_row(membership) }
        end
      end
      add_member_form if @rights.add_members?
    end
  end

  def member_row(membership)
    person = membership.person
    li(id: "org-unit-member-#{person.id}", class: "space-y-2 py-3 text-sm") do
      div(class: "flex flex-wrap items-baseline gap-x-3 gap-y-0.5") do
        if @rights.person?(person)
          a(href: tenant_org_person_path(person, unit: @unit.id, back: "edit", **compared), class: "font-medium text-link hover:text-link-hover underline") { person.name }
        else
          span(class: "font-medium text-default") { person.name }
        end
        span(class: "text-muted") { terms(membership) }
        unless membership.provider == ::OrgGraph::StructureAggregate::ESPALIA
          render Components::Kit::Badge.new("From #{HrisConfig.provider_label(membership.provider)}", leading_icon: :lock)
        end
      end
      stale_flag(membership) if @confirmations
      member_actions(membership) if @rights.member?(membership)
    end
  end

  def stale_flag(membership)
    render Views::Tenant::OrgGraph::StaleFlag.membership(@confirmations, membership, back_to: { return_to: "unit", unit: @unit.id, effective_on: @effective_on })
  end

  # Allocation is for admins and editors.
  def terms(membership)
    allocation = "#{(membership.allocation * 100).round}%" if membership.allocation && @rights.people?
    [ membership.role, allocation ].compact_blank.join(" · ")
  end

  def member_actions(membership)
    person = membership.person
    destinations = @rights.destinations(membership)
    div(class: "flex flex-wrap items-center gap-2") do
      if destinations.any?
        drawer_form(tenant_org_unit_member_path(@unit, person.id), method: "patch", class: "flex flex-1 gap-2 min-w-48") do
          select_id = "org-unit-move-#{person.id}"
          label(for: select_id, class: "sr-only") { "Move #{person.name} to" }
          select(id: select_id, name: "unit_id", required: true, class: "#{Components::Kit::Field::SELECT} flex-1 min-w-0") do
            option(value: "", disabled: true, selected: true) { "Move to…" }
            destinations.each { |unit| unit_option(unit) }
          end
          submit("Move", variant: :outline, aria_label: "Move #{person.name}")
        end
      end
      drawer_form(tenant_org_unit_member_path(@unit, person.id), method: "delete") do
        submit("Remove", variant: :ghost, tone: :danger, aria_label: "Remove #{person.name} from #{@unit.name}")
      end
    end
  end

  def add_member_form
    drawer_form(tenant_org_unit_members_path(@unit), class: "space-y-3") do
      picker(field: "person_ids[]", frame: "member-candidates", label: "Add people")
      div(class: @rights.people? ? "grid grid-cols-1 gap-3 sm:grid-cols-[1fr_8rem]" : "grid grid-cols-1 gap-3") do
        div do
          label(for: "org-unit-role", class: "block text-xs text-muted") { "Role (optional)" }
          input(type: "text", id: "org-unit-role", name: "role", class: "#{Components::Kit::Field::INPUT} mt-1")
        end
        allocation_field if @rights.people?
      end
      unless @unit.held_by_espalia?
        p(class: "text-xs text-muted") do
          "#{provider_label(@unit)} places the people it holds. Add here only people #{provider_label(@unit)} doesn't."
        end
      end
      submit("Add to #{@unit.name}", variant: :outline)
    end
  end

  def allocation_field
    div do
      label(for: "org-unit-allocation", class: "block text-xs text-muted") { "Allocation %" }
      input(type: "number", id: "org-unit-allocation", name: "allocation", min: 1, max: 100, step: 1,
            inputmode: "numeric", placeholder: "100", class: "#{Components::Kit::Field::INPUT} mt-1")
    end
  end

  # -- Structure ([#494](https://github.com/espaliahq/espalia/issues/494)) -------------------------------------------------------

  def structure
    section(id: "org-unit-structure", aria: { labelledby: "org-unit-structure-heading" }, class: "space-y-3 border-t border-default pt-4") do
      h3(id: "org-unit-structure-heading", class: "text-sm font-semibold text-default") { words("structure") }
      p(class: "text-sm text-muted") { "Its unit type comes from #{structure_name(@overview.structure_unit_of(@unit))}." }
      own_structure if @overview.declares_structure?(@unit)
      structure_links if @rights.structure?
    end
  end

  def own_structure
    names = @overview.structures.fetch(@unit.id).map(&:name)
    p(id: "org-unit-own-structure", class: "text-sm text-default") do
      "#{@unit.name} has its own structure, which the units beneath it use: #{names.to_sentence}."
    end
  end

  def structure_name(structure_unit_id) = Views::Tenant::OrgGraph::StructureStep.structure_name(@overview, structure_unit_id)

  def structure_links
    div(class: "flex flex-wrap gap-2") do
      if @overview.declares_structure?(@unit)
        reshape_link("Edit its unit types", edit_tenant_org_structure_path(@unit.id), label: "Edit the unit types beneath #{@unit.name}")
        reshape_link("Withdraw its structure", new_tenant_org_unit_structure_withdrawal_path(@unit, on: @effective_on, **compared),
                     tone: :danger, label: "Withdraw #{@unit.name}'s structure")
      else
        reshape_link("Give it its own structure", new_tenant_org_unit_structure_declaration_path(@unit, on: @effective_on, **compared),
                     label: "Give #{@unit.name} its own structure")
      end
    end
  end

  def sub_units
    return unless @rights.create_beneath?

    section(aria: { labelledby: "org-unit-sub-units" }, class: "space-y-3 border-t border-default pt-4") do
      h3(id: "org-unit-sub-units", class: "text-sm font-semibold text-default") { "Sub-units" }
      reshape_link("Add a unit beneath",
                   new_tenant_org_unit_creation_path(parent_id: @unit.id, on: @effective_on, **compared))
    end
  end

  # -- Retire, merge and split (#138) ---------------------------------------

  def reshape
    return unless !@unit.held_by_espalia? || @rights.reshape?

    section(aria: { labelledby: "org-unit-reshape" }, class: "space-y-3 border-t border-default pt-4") do
      h3(id: "org-unit-reshape", class: "text-sm font-semibold text-default") { "Split, merge or retire" }
      if !@unit.held_by_espalia?
        p(class: "flex items-center gap-1.5 text-sm text-muted") do
          icon(:lock, class: "size-4 shrink-0")
          plain "#{provider_label(@unit)} holds #{@unit.name}, so split, merge or retire it there."
        end
      elsif @rights.reshape?
        div(class: "flex flex-wrap gap-2") do
          reshape_link("Split", new_tenant_org_unit_split_path(@unit, on: @effective_on, **compared)) if @rights.split?
          reshape_link("Merge", new_tenant_org_unit_merge_path(@unit, on: @effective_on, **compared))
          reshape_link("Retire", new_tenant_org_unit_retirement_path(@unit, on: @effective_on, **compared), tone: :danger)
        end
      end
    end
  end

  def reshape_link(text, href, tone: :neutral, label: "#{text} #{@unit.name}")
    render Components::Kit::Button.new(variant: :outline, tone:, size: :sm, compact: true, href:,
                                       aria_label: label,
                                       data: { action: "effective-date#carry" }) { text }
  end

  # -- Shared ----------------------------------------------------------------

  def picker(field:, frame:, label:)
    render Views::Shared::PersonPicker.new(
      field_name: field,
      candidates_url: candidates_tenant_org_unit_path(@unit, frame:),
      frame_id: frame,
      label: label,
      placeholder: "Search people by name or email…"
    )
  end

  def drawer_form(action, method: "post", **attrs, &block)
    form(action:, method: "post", **attrs) do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      input(type: "hidden", name: "_method", value: method) unless method == "post"
      input(type: "hidden", name: "effective_on", value: @effective_on)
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
