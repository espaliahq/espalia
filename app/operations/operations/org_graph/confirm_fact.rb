# frozen_string_literal: true

# Says that a fact Espalia holds about a person is still true, which clears
# its stale flag (#142). A membership names its unit; any other fact is one
# of the person's own, such as their title or site.
#
# A membership needs the rights to change it; a person fact needs
# OrgGraphPolicy#edit_structure?. It takes no effective_on: a confirmation is
# dated the day it is made, as org_fact_ages reads its time.
class Operations::OrgGraph::ConfirmFact < Operations::Base
  include Operations::OrgGraph::UnitWrite

  description "Confirm that a fact Espalia holds about a person is still true, so it is no longer stale. " \
              "A membership names its unit in unit_id; any other fact is the person's own. " \
              "A fact an HRIS supplies is confirmed by each sync and can't be confirmed here. " \
              "A confirmation is dated the day it is made."
  approval :mcp_client
  # The fact's age is read from when the confirmation happened, so a date the caller names would be ignored.
  parameters.delete(:effective_on)

  parameter :person_id, String, required: true
  parameter :fact, String, required: true, allowed: OrgGraph::PersonAggregate.confirmable_facts
  parameter :unit_id, String, allow_blank: false
  requires_when :unit_id, if: :fact, equals: OrgGraph::FactConfirmation::MEMBERSHIP
  forbids_when :unit_id, if: :fact, in: OrgGraph::PersonAggregate.confirmable_facts.excluding(OrgGraph::FactConfirmation::MEMBERSHIP)

  # A person fact reads no unit, so an admin or an editor confirms one during
  # a structure rebuild too, without the Units view's gate.
  def policy_check
    return super if params[:fact] == ::OrgGraph::FactConfirmation::MEMBERSHIP
    return authorize(:org_graph, :show?) if Pundit.policy!(context, :org_graph).edit_structure?

    super
  end

  # @return [Hash] `{ person_id, fact, unit_id, confirmed_on }`
  def perform
    fact = params[:fact]
    if fact == ::OrgGraph::FactConfirmation::MEMBERSHIP
      unit_id = live_unit!(:unit_id).id
      person_handler.check_membership!(person_id!(:person_id), unit_id)
    else
      person_handler.check_structure!
    end
    person = person!(:person_id)

    confirmed_on = ::Tenant.today.iso8601
    person_handler.confirm_fact(person.id, fact, unit_id:, effective_on: confirmed_on)
    { person_id: person.id, fact:, unit_id:, confirmed_on: }
  end
end
