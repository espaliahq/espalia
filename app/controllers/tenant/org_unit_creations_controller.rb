# frozen_string_literal: true

# Creates a unit Espalia holds ([#1015](https://github.com/espaliahq/espalia/issues/1015)),
# beneath the unit named by parent_id or, without one, at the top. The step
# opens as a drawer over the Units view.
class Tenant::OrgUnitCreationsController < ApplicationController
  include OrgGraphDrawer
  include OrgGraphComparison

  # GET /tenant/org_graph/unit_creation/new?parent_id=
  def new
    authorize_units!
    parent = authorized_parent
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: parent&.id)
    above, withdrawn = withdrawn_days(overview, parent, step_date)
    render_drawer(overview, parent) do
      Views::Tenant::OrgGraph::CreationStep.new(
        parent:, overview:, effective_on: step_date, alert: flash[:drawer_alert], withdrawn_into: above, withdrawn:,
        withdrawn_editable: withdrawn.nil? || may_edit_above?(overview, above),
        name: plain_param(:name), level_id: plain_param(:level_id), withdrawn_level_id: plain_param(:withdrawn_level_id)
      )
    end
  end

  # POST /tenant/org_graph/unit_creation
  def create
    authorize_units!
    parent = authorized_parent
    if (prompt = withdrawn_days_prompt(parent))
      return redirect_to step_path(parent), flash: { drawer_alert: prompt }
    end

    created = Operations::OrgGraph::CreateUnit.call(context: pundit_user, params: with_date(
      { name: params[:name], level_id: params[:level_id], parent_id: parent&.id }.compact.merge(withdrawn_option(parent))
    ))
    redirect_to edit_tenant_org_unit_path(created[:unit_id], on: drawer_on, **comparison_params), status: :see_other,
                notice: "Created #{created[:name]}."
  rescue *FAILURES => e
    redirect_to step_path(parent), flash: { drawer_alert: readable(e.message) }
  end

  private

  # A parent the viewer may not create beneath is refused as one that isn't
  # there, so the step doesn't say which units exist.
  #
  # @return [OrgUnit, nil] nil for the top
  def authorized_parent
    asked_again_under_guard do
      parent = parent_id && OrgUnit.live.find_by(id: parent_id)
      next parent if (parent_id.nil? || parent) && policy(:org_graph).create_unit?(parent)

      raise Pundit::NotAuthorizedError, query: :create_unit?, record: :org_graph, policy: policy(:org_graph)
    end
  end

  def parent_id = plain_param(:parent_id)

  def step_date = plain_param(:on) || effective_on || Tenant.today.iso8601

  def drawer_path = new_tenant_org_unit_creation_path(parent_id:, on: drawer_on, **comparison_params)

  def step_path(parent)
    new_tenant_org_unit_creation_path(parent_id: parent&.id, on: effective_on, name: params[:name].presence,
                                      level_id: plain_param(:level_id), withdrawn_level_id: plain_param(:withdrawn_level_id),
                                      **comparison_params)
  end

  # The structure the withdrawn days of the parent's answer to, and its rules
  # then; none when the date holds across no withdrawal of the structure in
  # force beneath the parent today, as the step offers only its types. The
  # write refuses any other such date by name.
  #
  # @return [Array(String, OrgGraph::StructureAggregate::WithdrawnRules), nil]
  def withdrawn_days(overview, parent, on)
    return unless parent

    held, above = structure.structures_held_beneath(parent.id, on)
    return unless held && held == overview.structure_beneath(parent)
    return if above && overview.unit(above).nil?

    withdrawn = structure.withdrawn_rules_held_beneath(parent.id, on)
    [ above, withdrawn ] if withdrawn
  rescue ArgumentError, RuntimeError # not a date, or no rules stood above then: the write says which
    nil
  end

  # @param above [String, nil] nil for the organisation's structure
  def may_edit_above?(overview, above) = policy(:org_graph).edit_structure_of?(above && overview.unit(above))

  # A date changed on the step to one across a withdrawal arrives without the
  # withdrawn type the step asks for only then, so it goes back to ask.
  def withdrawn_days_prompt(parent)
    return unless effective_on && parent && plain_param(:withdrawn_level_id).nil?

    overview = OrgGraph::UnitsOverview.new(selected_unit_id: parent.id)
    above, withdrawn = withdrawn_days(overview, parent, effective_on)
    return unless withdrawn && may_edit_above?(overview, above)

    into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, overview.structure_beneath(parent))
    "#{into.upcase_first} stood withdrawn on some of the days from #{effective_on}. Choose the unit's type on those days."
  end

  # Sent only while the date still holds across a withdrawal, as the command
  # refuses a withdrawn type for any other creation.
  def withdrawn_option(parent)
    level = plain_param(:withdrawn_level_id)
    return {} unless level && parent
    return {} if structure.structures_held_beneath(parent.id, effective_on || Tenant.today.iso8601).empty?

    { withdrawn_level_id: level }
  rescue ArgumentError # not a date: the write refuses it
    {}
  end

  def structure = @structure ||= OrgGraph::Repository.new.load_structure

  def render_drawer(overview, parent)
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      drawer: yield,
      retired_roots:,
      **comparison_slots(unit_id: parent&.id)
    )
  end
end
