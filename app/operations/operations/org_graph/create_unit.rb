# frozen_string_literal: true

# Creates a unit Espalia holds, beneath a live unit or at the top
# ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
#
# Approval is :in_app, as MoveUnit's: a creation places a unit in the tree as a
# move does, and with a withdrawn type it changes a second structure.
class Operations::OrgGraph::CreateUnit < Operations::Base
  include Operations::OrgGraph::UnitWrite
  prepend Operations::OrgGraph::PlanWrite

  description "Create a unit in the Org Graph that Espalia holds, beneath parent_id or at the top when it is omitted, " \
              "from effective_on (today by default). level_id is its type: one of the structure in force beneath the " \
              "parent that Espalia supplies and that may sit there. The caller needs the right to change the parent, " \
              "or for a unit at the top the organisation's structure. A creation dated before a day the structure " \
              "beneath the parent was withdrawn, or declared again, takes each set of rules on the days it was in " \
              "force: level_id is its type while the structure stood declared, and withdrawn_level_id its type while " \
              "it stood withdrawn, a type of the structure above that may sit beneath the parent there. That also " \
              "needs the right to change the structure above."
  approval :in_app

  parameter :name, String, required: true, allow_blank: false
  parameter :level_id, String, required: true, schema: { format: "uuid" }
  parameter :parent_id, String, allow_blank: false, schema: { format: "uuid" }
  parameter :withdrawn_level_id, String, allow_blank: false, schema: { format: "uuid" }

  # @return [Hash] `{ unit_id, name, parent_id, level_id, effective_on }`, and withdrawn_level_id when given
  def perform
    name = params[:name].strip
    raise Operations::Base::ParameterError, "name can't be blank" if name.empty?

    created = { unit_id: SecureRandom.uuid_v7, name:, parent_id: params[:parent_id] && uuid!(:parent_id).downcase,
                level_id: uuid!(:level_id).downcase, effective_on: }
    created[:withdrawn_level_id] = uuid!(:withdrawn_level_id).downcase if params[:withdrawn_level_id]
    # Asked first, so mid-rebuild the caller hears that rather than the handler's refusal.
    granted_under_guard? { it.create_unit?(OrgUnit.live.find_by(id: created[:parent_id])) } if created[:parent_id]
    refusing_as_parameter_errors do
      structure_handler.create_unit(created[:unit_id], name, **created.except(:unit_id, :name), **plan)
    rescue OrgGraph::StructureAggregate::UnitUnavailable => e
      raise Operations::Base::ParameterError, e.retired_name ? "#{e.retired_name} is retired" : "parent_id names no unit in the Org Graph"
    end
    created
  end
end
