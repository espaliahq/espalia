# frozen_string_literal: true

# "Change it back" for a whole group of a unit's activity (#137).
#
# It covers every entry of one cause in every unit it touched. A change that
# can't be changed back comes back as invalid params with its reason; one the
# caller lacks the rights for, as not authorized with its reason.
class Operations::OrgGraph::ChangeBackGroup < Operations::Base
  description "Change back every change made under one cause, by the cause_id of a group from " \
              "org_graph_activity. Reverses it in every unit it touched, not just the one read, as new " \
              "changes; history keeps both. Refused as a whole, with the reason, unless every part can " \
              "be changed back, so never for a change back that withdrew a change to a unit restored on a later day. A unit's retirement changes back only this way, with the structure it gave " \
              "up and the members it ended, apart from anyone who wasn't here on every day since: left_out names them, " \
              "and they stay out. One made through a succession can't. ends_kept counts the last days, " \
              "held back by the retirement, that stayed where they were; one person can have several. Admins and Org Graph " \
              "editors only."
  category :write
  approval :mcp_client

  parameter :cause_id, String, required: true, allow_blank: false

  def policy_check
    authorize :org_graph, :edit_structure?
  end

  # @return [Hash] `:cause_id`, `:unit_ids` every unit it touched, `:ends_kept`
  #   how many ends a retirement held back stayed where they were, `:left_out`
  #   the people a brought-back unit left out, each `{ person_id:, name: }`
  # @raise [Operations::Base::ParameterError] when the group can't be changed back
  def perform
    unit_ids = OrgUnitActivity.caused_by(params[:cause_id]).pluck(:unit_id).uniq
    handler = ::OrgGraph::ChangeBackHandler.new(actor: context)
    ends_kept = handler.change_back_group(params[:cause_id])
    { cause_id: params[:cause_id], unit_ids:, ends_kept:, left_out: left_out(handler.left_out_ids) }
  rescue RuntimeError => e
    raise ParameterError, e.message
  end

  private

  def left_out(person_ids)
    names = Person.where(id: person_ids).pluck(:id, :name).to_h
    person_ids.map { { person_id: it, name: names[it] } }
  end
end
