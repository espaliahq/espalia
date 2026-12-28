# frozen_string_literal: true

# Creates a unit beneath a parent or at the top ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
# It asks for a name, a type of the structure it joins, and a date. A date
# across a withdrawal of that structure also asks for its type on the
# withdrawn days, in the structure above.
class Views::Tenant::OrgGraph::CreationStep < Views::Base
  include Phlex::Rails::Helpers::Routes
  include Views::Tenant::OrgGraph::KeepsComparison

  DATE_ID = "org-unit-step-effective-on"

  # @param parent [OrgUnit, nil] nil for the top
  # @param overview [OrgGraph::UnitsOverview]
  # @param effective_on [String] ISO date the step opens with
  # @param alert [String, nil] why the last attempt was refused
  # @param withdrawn_into [String, nil] the structure the withdrawn days answer to; nil for the organisation's
  # @param withdrawn [OrgGraph::StructureAggregate::WithdrawnRules, nil] nil when the date holds across no withdrawal
  # @param withdrawn_editable [Boolean] whether the viewer may change that structure, which the creation also does
  # @param name [String, nil] what a refused attempt sent, carried back
  # @param level_id [String, nil]
  # @param withdrawn_level_id [String, nil]
  def initialize(parent:, overview:, effective_on:, alert: nil, withdrawn_into: nil, withdrawn: nil,
                 withdrawn_editable: true, name: nil, level_id: nil, withdrawn_level_id: nil)
    @parent = parent
    @overview = overview
    @effective_on = effective_on
    @alert = alert
    @withdrawn_into = withdrawn_into
    @withdrawn = withdrawn
    @withdrawn_editable = withdrawn_editable
    @name = name
    @level_id = level_id
    @withdrawn_level_id = withdrawn_level_id
  end

  def view_template
    render Views::Tenant::OrgGraph::Drawer.new(title:, close_href: tenant_org_graph_path(unit: @parent&.id, **compared)) do
      div(class: "space-y-6") do
        back_link
        render Components::Kit::Alert.new(tone: :danger, role: "alert", id: "org-unit-alert") { @alert } if @alert
        body
      end
    end
  end

  private

  def title = @parent ? "Add a unit beneath #{@parent.name}" : "New unit"

  def back_link
    href = @parent ? edit_tenant_org_unit_path(@parent, **compared) : tenant_org_graph_path(**compared)
    a(href:, class: "inline-block text-sm text-link hover:underline") { @parent ? "Back to #{@parent.name}" : "Back to the Org Graph" }
  end

  def body
    p(class: "text-sm text-default") do
      if @parent
        "The new unit sits beneath #{@parent.name}, in #{structure_name(into_id)}."
      else
        "The new unit sits at the top of #{structure_name(nil)}."
      end
    end
    form(action: tenant_org_unit_creation_path, method: "post", class: "space-y-4") do
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      comparison_fields
      input(type: "hidden", name: "parent_id", value: @parent.id) if @parent
      name_field
      type_field("org-unit-creation-type", "level_id", "Type", kinds, @level_id)
      withdrawn_field if @withdrawn
      date_field
      render(Components::Kit::Button.new(variant: :solid, tone: :brand, type: :submit)) { "Create unit" }
    end
  end

  def name_field
    div do
      label(for: "org-unit-creation-name", class: "block text-sm font-medium text-default") { "Name" }
      input(type: "text", id: "org-unit-creation-name", name: "name", value: @name, required: true,
            class: "#{Components::Kit::Field::INPUT} mt-1 w-full")
    end
  end

  def type_field(id, name, text, choices, selected)
    div do
      label(for: id, class: "block text-sm font-medium text-default") { text }
      select(id:, name:, required: true, class: "#{Components::Kit::Field::SELECT} mt-1 w-full") do
        choices.each { |kind| option(value: kind.id, selected: kind.id == selected) { kind.name } }
      end
    end
  end

  def withdrawn_field
    p(id: "org-unit-creation-withdrawn", class: "text-sm text-default") do
      "#{structure_name(into_id).upcase_first} stood withdrawn on some of the days from #{@effective_on}. " \
        "On those days the unit sits in #{structure_name(@withdrawn_into)}."
    end
    if @withdrawn_editable
      type_field("org-unit-creation-withdrawn-type", "withdrawn_level_id",
                 "Type on the days #{structure_name(into_id)} stood withdrawn", withdrawn_kinds, @withdrawn_level_id)
    else
      p(id: "org-unit-step-blocked", class: "text-sm text-default") do
        "From that date the creation also changes #{structure_name(@withdrawn_into)}, and you can't change it. Choose a later date."
      end
    end
  end

  def date_field
    div do
      label(for: DATE_ID, class: "block text-sm font-medium text-default") { "Takes effect" }
      input(type: "date", id: DATE_ID, name: "effective_on", value: @effective_on, required: true,
            class: "#{Components::Kit::Field::INPUT} mt-1 sm:w-48")
    end
  end

  def into_id = @overview.structure_beneath(@parent)

  def structure_name(structure_unit_id) = Views::Tenant::OrgGraph::StructureStep.structure_name(@overview, structure_unit_id)

  # The types Espalia supplies that may sit beneath the parent, or at the
  # top. When none fits, the full list lets the command say why.
  def kinds
    taxonomy = @overview.taxonomy_of(into_id)
    parent_kind = @overview.seated_parent_kind(@parent)
    espalia = taxonomy.kinds.select { it.provider == ::OrgGraph::Taxonomy::ESPALIA }
    fitting = espalia.select { parent_kind ? taxonomy.allows?(it.id, beneath: parent_kind) : it.top? }
    fitting.presence || espalia
  end

  def withdrawn_kinds
    changeable = @withdrawn.rules.kinds.select { @withdrawn.changeable_kind_ids.include?(it.id) }
    fitting = changeable.select { @withdrawn.fitting_kind_ids.include?(it.id) }
    fitting.presence || changeable
  end
end
