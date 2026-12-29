# frozen_string_literal: true

# The people an HRIS supplied that no connected HRIS keeps up to date (#1203):
# after a disconnect, everyone it supplied; after a switch, the old provider's
# people. Nobody is marked left for it. Each stays as they are until an admin
# reviews them, and leaves the list on leaving, on being forgotten, or once
# their HRIS is connected again.
class Integrations::HrisPeopleToReview
  Person = Data.define(:id, :name)
  # @!attribute [r] provider
  #   @return [String] the HRIS that supplied them
  # @!attribute [r] held_facts
  #   @return [Array<String>] the facts that HRIS still supplies, in
  #     {OrgGraph::StructureAggregate::FACTS} order, read from the structure
  #     stream as the refusal of a change by hand reads them, so a Structure
  #     rebuild can't empty the list while that refusal stands.
  # @!attribute [r] people
  #   @return [Array<Person>] by name
  Group = Data.define(:provider, :held_facts, :people)

  # @param tenant [Tenant]
  # @return [Array<Group>] one per provider, by provider; empty when nobody waits
  def self.for(tenant)
    people = ::Person.admitted.hris_managed.where.not(external_id: nil)
    people = people.where.not(hris_source: tenant.hris_config.provider) if tenant.hris_config.connected?(tenant)

    groups = people.order(:name, :id).pluck(:hris_source, :id, :name).group_by(&:first).sort
    return [] if groups.empty?

    providers = OrgGraph::Repository.new.fact_providers
    groups.map do |provider, rows|
      held_facts = OrgGraph::StructureAggregate::FACTS.select { providers[it] == provider }
      Group.new(provider:, held_facts:, people: rows.map { |_, id, name| Person.new(id:, name:) })
    end
  end
end
