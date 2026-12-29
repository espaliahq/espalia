# frozen_string_literal: true

# The HRIS page's People to review card (#1203), for an agent: who an HRIS
# supplied that no connected HRIS keeps up to date. People by id and name only,
# never an address or an HRIS id.
class Operations::Integrations::HrisPeopleToReview < Operations::Base
  description "List the people an HRIS supplied that no connected HRIS keeps up to date: after a disconnect, " \
              "everyone it supplied; after a switch to another HRIS, the people the old one supplied. Nobody " \
              "is marked left for it. Each stays as they are until an admin reviews them, and leaves the list " \
              "on leaving, on being forgotten, or once that HRIS is connected again. Grouped by the HRIS that " \
              "supplied them (provider), with held_facts, the facts that HRIS still supplies: a change to one of " \
              "them by hand, a leaving included, is refused until the fact is handed back to Espalia with " \
              "org_graph_set_fact_provider. People by id and name only, sorted by name. Admins only."
  category :read
  approval :none

  def policy_check
    authorize :integrations, :show?
  end

  # @return [Hash] count and groups
  def perform
    groups = Integrations::HrisPeopleToReview.for(ActsAsTenant.current_tenant)

    {
      count: groups.sum { it.people.size },
      groups: groups.map do |group|
        { provider: group.provider, held_facts: group.held_facts,
          people: group.people.map { { person_id: it.id, person_name: it.name } } }
      end
    }
  end
end
