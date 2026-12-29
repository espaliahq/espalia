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
              "up and the members it ended; one made through a succession can't. ends_kept counts the last days, " \
              "held back by the retirement, that stayed where they were; one person can have several. A retired unit's " \
              "structure whose type another structure held since comes back only with held_types naming each such " \
              "type: leave_out brings it back without the type, new_id under a new id with the same name, and a " \
              "unit of that type coming back with it takes the new id. Admins and Org Graph editors only."
  category :write
  approval :mcp_client

  HELD_CHOICES = %w[leave_out new_id].freeze
  HELD_TYPES_SCHEMA = {
    type: "object", additionalProperties: { type: "string", enum: HELD_CHOICES },
    description: "each level_id of a structure the change back brings back that another structure held since => " \
                 "leave_out or new_id"
  }.freeze

  parameter :cause_id, String, required: true, allow_blank: false
  parameter :held_types, Hash, schema: HELD_TYPES_SCHEMA, allow_blank: false

  def policy_check
    authorize :org_graph, :edit_structure?
  end

  # @return [Hash] `:cause_id`, `:unit_ids` every unit it touched, `:ends_kept`
  #   how many ends a retirement held back stayed where they were
  # @raise [Operations::Base::ParameterError] when the group can't be changed back, or a held type's choice is neither
  def perform
    unit_ids = OrgUnitActivity.caused_by(params[:cause_id]).pluck(:unit_id).uniq
    ends_kept = ::OrgGraph::ChangeBackHandler.new(actor: context).change_back_group(params[:cause_id], held_kinds:)
    { cause_id: params[:cause_id], unit_ids:, ends_kept: }
  rescue RuntimeError => e
    raise ParameterError, e.message
  end

  private

  def held_kinds
    held = params[:held_types].to_h.to_h { |level_id, choice| [ level_id.to_s.downcase, choice.to_s ] }
    raise ParameterError, "held_types takes leave_out or new_id for each type" unless (held.values - HELD_CHOICES).empty?

    held.transform_values(&:to_sym)
  end
end
