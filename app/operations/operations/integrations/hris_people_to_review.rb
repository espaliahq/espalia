# frozen_string_literal: true

# The HRIS page's People to review card (#1203), for an agent: who an HRIS
# supplied that no connected HRIS keeps up to date. People by id and name only,
# never an address or an HRIS id.
class Operations::Integrations::HrisPeopleToReview < Operations::Base
  LIMIT = 100

  description "List the people an HRIS supplied that no connected HRIS keeps up to date: after a disconnect, " \
              "everyone it supplied; after a switch to another HRIS, the people the old one supplied. Nobody " \
              "is marked left for it. Each stays as they are until an admin reviews them, and leaves the list " \
              "on leaving, on being forgotten, or once that HRIS is connected again. Grouped by the HRIS that " \
              "supplied them (provider), with count, everyone in the group, and held_facts, the facts that HRIS " \
              "still supplies: a change to one of them by hand, a leaving too while employment_status is among them, is refused until the fact is " \
              "handed back to Espalia with org_graph_set_fact_provider. A team place that HRIS gave them stays " \
              "its own too: moving someone out of that team is refused until the team's level is handed back with " \
              "integrations_hand_back_hris_level. People by id and name only, sorted by name, at most " \
              "#{LIMIT} per group from offset; next_offset gives the offset for the rest, or null. Admins only."
  category :read
  approval :none

  parameter :offset, Integer

  def policy_check
    authorize :integrations, :show?
  end

  # @return [Hash] count and groups
  def perform
    offset = [ params[:offset].to_i, 0 ].max
    groups = Integrations::HrisPeopleToReview.for(ActsAsTenant.current_tenant, limit: LIMIT, offset:)

    {
      count: groups.sum(&:count),
      groups: groups.map do |group|
        { provider: group.provider, held_facts: group.held_facts, count: group.count,
          people: group.people.map { { person_id: it.id, person_name: it.name } },
          next_offset: (offset + LIMIT if offset + LIMIT < group.count) }
      end
    }
  end
end
