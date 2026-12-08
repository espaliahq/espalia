# frozen_string_literal: true

# Marks someone as left, or back, from the person drawer ([#700](https://github.com/espaliahq/espalia/issues/700)), through the
# same operations as MCP. Each takes its own date, so the drawer's date for
# team changes doesn't move a leaving.
class Tenant::OrgPersonLeavingsController < ApplicationController
  include OrgPersonDrawer

  # POST /tenant/org_graph/people/:org_person_id/leaving
  def create
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { left_notice(marked) }) do
      Operations::OrgGraph::RecordLeaving.call(context: pundit_user, params: dated(:left_on))
    end
  end

  # DELETE /tenant/org_graph/people/:org_person_id/leaving
  def destroy
    authorize :org_graph, :edit_structure?
    write(notice: ->(marked) { "Marked #{@person.name} as returned on #{day(marked)}." }, status: :see_other) do
      Operations::OrgGraph::RecordReturn.call(context: pundit_user, params: dated(:returned_on))
    end
  end

  private

  def left_notice(marked)
    return "Marked #{@person.name} as left on #{day(marked)}." if marked[:changed]

    "#{@person.name} was already marked as left on #{day(marked)}; nothing changed."
  end

  # The date the Org Graph recorded, which for a return on the leaving date is the next day.
  def day(marked) = I18n.l(Date.iso8601(marked[:effective_on]), format: "%-d %b %Y")

  # A nested, repeated or empty structured date gets a plain refusal, not a
  # type error or today's date.
  def dated(name)
    unless params[name].nil? || params[name].is_a?(String)
      raise Operations::Base::ParameterError, "Give one date, like 2026-11-13."
    end

    { person_id: @person.id, effective_on: plain_param(name) }.compact
  end
end
