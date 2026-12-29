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
  #     {OrgGraph::StructureAggregate::FACTS} order. A change to one by hand
  #     is refused until it is handed back to Espalia.
  # @!attribute [r] people
  #   @return [Array<Person>] by name
  Group = Data.define(:provider, :held_facts, :people)

  # @param tenant [Tenant]
  # @return [Array<Group>] one per provider, by provider; empty when nobody waits
  def self.for(tenant)
    people = ::Person.admitted.hris_managed.where.not(external_id: nil)
    people = people.where.not(hris_source: tenant.hris_config.provider) if tenant.hris_config.connected?(tenant)

    people.order(:name, :id).pluck(:hris_source, :id, :name).group_by(&:first).sort.map do |provider, rows|
      Group.new(provider:, held_facts: held_facts(provider), people: rows.map { |_, id, name| Person.new(id:, name:) })
    end
  end

  # @param provider [String]
  # @return [Array<String>]
  def self.held_facts(provider)
    OrgGraph::StructureAggregate::FACTS & OrgFactProvider.where(provider:).pluck(:fact)
  end
  private_class_method :held_facts
end
