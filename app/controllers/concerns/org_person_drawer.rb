# frozen_string_literal: true

# What the person drawer's controllers share (#132): the person, and the unit
# open behind the drawer. Writes are OrgGraphDrawer's.
module OrgPersonDrawer
  extend ActiveSupport::Concern
  include OrgGraphDrawer
  include OrgGraphComparison

  included do
    before_action :set_person
  end

  private

  def set_person
    @person = Person.find(params[:org_person_id] || params[:id])
  rescue ActiveRecord::RecordNotFound
    authorize :org_graph, :edit_structure?
    redirect_to tenant_org_graph_path(unit: unit_param, **comparison_params), alert: "That person isn't in this workspace."
  end

  # Someone who opens the Units view and is an admin, an editor, or in the
  # person's manager chain. Anyone else is
  # refused alike, so the drawer doesn't say who exists.
  def authorize_person!
    authorize :org_graph, :show_units?
    return if policy(:org_graph).show_person?(@person)

    raise Pundit::NotAuthorizedError, query: :show_person?, record: :org_graph, policy: policy(:org_graph)
  end

  # A day the Org Graph recorded, as the notice names it.
  def day(iso) = I18n.l(Date.iso8601(iso), format: "%-d %b %Y")

  # The person and one date field, for an operation that takes it as `as`.
  # A nested, repeated or empty structured date gets a plain refusal, not a
  # type error or today's date. A correction refuses a blank date too, which
  # would otherwise move the date to today.
  def dated(name, as: :effective_on, required: false)
    unless params[name].nil? || params[name].is_a?(String)
      raise Operations::Base::ParameterError, "Give one date, like 2026-11-13."
    end
    raise Operations::Base::ParameterError, "Give a date, like 2026-11-13." if required && plain_param(name).blank?

    { person_id: @person.id, as => plain_param(name) }.compact
  end

  # The value the drawer showed when it was opened, sent back so the write is
  # refused if someone changed it since.
  def read_back(name) = { name => (params[name] if params[name].is_a?(String)) }.compact

  # The unit open behind the drawer, kept so closing returns to it.
  def unit_param = plain_param(:unit)

  # "edit" when the person was opened from the unit drawer, so closing reopens it.
  def back_param = ("edit" if params[:back] == "edit" && unit_param)

  def close_path = back_param ? edit_tenant_org_unit_path(unit_param, **comparison_params) : tenant_org_graph_path(unit: unit_param, **comparison_params)

  def drawer_path = tenant_org_person_path(@person, on: drawer_on, unit: unit_param, back: back_param, **comparison_params)
end
