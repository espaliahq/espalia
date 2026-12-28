# frozen_string_literal: true

# What the unit drawer's controllers share (#124): the unit, the gate, and
# writes for several people at once. The rest is OrgGraphDrawer's.
module OrgUnitDrawer
  extend ActiveSupport::Concern
  include OrgGraphDrawer
  include OrgGraphComparison

  included do
    before_action :set_unit
  end

  private

  # A unit not yet replayed by a structure rebuild is looked for again under
  # the guard, so it reads as the rebuild rather than as missing.
  def set_unit
    id = params[:org_unit_id] || params[:id]
    @unit = OrgUnit.live.find_by(id:) || structure_read { OrgUnit.live.find_by(id:) }
    return if @unit

    authorize_units!
    return render_turbo_frame_recovery("That unit isn't in the Org Graph. Reload to see the Units page.") if turbo_frame_request?

    redirect_to tenant_org_graph_path(**comparison_params), alert: "That unit isn't in the Org Graph."
  end

  # Runs one write per person. A refusal partway says how many were saved
  # before it, since those stay saved.
  #
  # @param person_ids [Array<String>]
  # @yieldparam person_id [String]
  def write_each(person_ids, notice:)
    saved = 0
    write(notice:) do
      person_ids.each { |person_id| yield person_id; saved += 1 }
    rescue *OrgGraphDrawer::FAILURES => e
      raise if saved.zero?

      raise e.class, "Saved #{saved} of #{person_ids.size}. #{readable(e.message)}"
    end
  end

  # What a structure step's form sent, carried back to it when the write is
  # refused, so every choice stays made ([#526](https://github.com/espaliahq/espalia/issues/526)).
  def carried_choices = params.to_unsafe_h.slice("conversion", "withdrawn_conversion", "names")

  # The type each held type becomes, keyed by the held type.
  def conversion = choices_param(:conversion)

  # Anything but a set of choices (`conversion=x`, `conversion[a][b]=c`) is
  # refused rather than read as none, which would let the write go through.
  def choices_param(name)
    choices = params[name].presence or return {}
    choices = choices.to_unsafe_h if choices.is_a?(ActionController::Parameters)
    return choices if choices.is_a?(Hash) && choices.values.all?(String)

    raise Operations::Base::ParameterError, "#{name.to_s.humanize} must be a set of choices"
  end

  def drawer_path = edit_tenant_org_unit_path(@unit, on: drawer_on, **comparison_params)

  # Whether moving the unit beneath the parent on the drawer's date takes it
  # into another structure. One withdrawn since counts only for a caller who
  # may change it ({OrgGraph::StructureCrossing}).
  def crosses_structures?(parent_id)
    may_change = ->(unit_id) { policy(:org_graph).edit_structure_of?(OrgUnit.find_by(id: unit_id)) }
    OrgGraph::StructureCrossing.new(@unit, parent_id, on: effective_on, may_change:).crosses?
  end

  # The date a drawer step opens with: the one carried in, or today.
  def step_date = plain_param(:on) || effective_on || Tenant.today.iso8601

  # Renders a drawer over the Units view, opened at the unit.
  #
  # @yieldparam overview [OrgGraph::UnitsOverview]
  # @yieldparam rights [OrgGraphPolicy::UnitRights]
  # @yieldreturn [Phlex::SGML] the drawer
  def render_drawer
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: @unit.id)
    render Views::Tenant::OrgGraph::ShowView.new(
      overview:,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a },
      drawer: yield(overview, OrgGraphPolicy::UnitRights.new(policy(:org_graph), @unit, overview)),
      retired_roots:,
      **comparison_slots(unit_id: @unit.id)
    )
  end
end
