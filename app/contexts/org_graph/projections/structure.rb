# frozen_string_literal: true

# Synchronous projection of a tenant's current structure: its taxonomy levels,
# its unit tree, and who provides each level and each kind of person fact.
#
# Writes `org_taxonomy_levels`, `org_units`, `org_unit_successions`,
# `org_unit_owners` and `org_fact_providers`, and nothing else writes them. The level and unit
# primary keys are event-carried ids, so references survive a rebuild.
# A level's effective_on is the date its name or place last changed. Its
# parent_level_ids and top hold the rules it states, and stay null on a level
# that never stated them, so {OrgTaxonomyLevel.taxonomy} derives the legacy rule.
# A declared structure's copied_from_level_id names the type a level copies.
# A move or type change changed back on its own day is withdrawn, with every
# change back traced to it, so its units read as if none had been made.
#
class OrgGraph::Projections::Structure
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/structure"

  # Reads the structure's tables once no rebuild holds them, refusing with
  # {ProjectionVersion::Rebuilding} while one does. Nothing the request read
  # before, or during a rebuild, answers here: its query cache is cleared.
  #
  # @yield the reads
  # @return [Object] what the block returns
  def self.read(&)
    ProjectionVersion.unless_rebuilding(PROJECTION_NAME) do
      ActiveRecord::Base.connection.clear_query_cache
      ActiveRecord::Base.uncached(&)
    end
  end

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  CODE_VERSION = 4

  # @return [Array<Class>]
  def self.handled_events
    [
      OrgGraph::Events::TaxonomyDefined,
      OrgGraph::Events::UnitCreated,
      OrgGraph::Events::UnitRenamed,
      OrgGraph::Events::UnitMoved,
      OrgGraph::Events::UnitKindChanged,
      OrgGraph::Events::UnitRetired,
      OrgGraph::Events::UnitReinstated,
      OrgGraph::Events::UnitSucceeded,
      OrgGraph::Events::UnitHandedOver,
      OrgGraph::Events::LevelProviderSet,
      OrgGraph::Events::FactProviderSet,
      OrgGraph::Events::UnitOwnerAdded,
      OrgGraph::Events::UnitOwnerRemoved
    ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) do
      OrgUnitSuccession.where(tenant_id: tenant.id).delete_all
      OrgUnitOwner.where(tenant_id: tenant.id).delete_all
      OrgUnit.where(tenant_id: tenant.id).delete_all
      OrgTaxonomyLevel.where(tenant_id: tenant.id).delete_all
      OrgFactProvider.where(tenant_id: tenant.id).delete_all
    end
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) { handle(event) }
  end

  private

  def handle(event)
    remember_folded(event)
    case event
    when OrgGraph::Events::TaxonomyDefined then handle_taxonomy_defined(event.data)
    when OrgGraph::Events::UnitCreated then handle_unit_created(event.data)
    when OrgGraph::Events::UnitRenamed then update_unit(event.data, name: event.data[:name], name_effective_on: event.data[:effective_on])
    when OrgGraph::Events::UnitMoved then handle_unit_moved(event.data).then { refold_withdrawn(event) }
    when OrgGraph::Events::UnitKindChanged then update_unit(event.data, level_id: event.data[:level_id]).then { refold_withdrawn(event) }
    when OrgGraph::Events::UnitRetired then update_unit(event.data, retired_on: event.data[:effective_on])
    when OrgGraph::Events::UnitReinstated then update_unit(event.data, retired_on: nil)
    when OrgGraph::Events::UnitSucceeded then handle_unit_succeeded(event.data)
    when OrgGraph::Events::UnitHandedOver then update_unit(event.data, provider: event.data[:provider], external_ref: event.data[:external_ref])
    when OrgGraph::Events::LevelProviderSet then handle_level_provider_set(event.data)
    when OrgGraph::Events::FactProviderSet then handle_fact_provider_set(event.data)
    when OrgGraph::Events::UnitOwnerAdded then handle_unit_owner_added(event.data)
    when OrgGraph::Events::UnitOwnerRemoved then handle_unit_owner_removed(event.data)
    end
  end

  # Positions are cleared first so a reorder can't trip the unique index. The
  # event names one structure, so the other structures' levels stay as they are.
  def handle_taxonomy_defined(data)
    levels = data[:levels].map { |level| level.to_h.symbolize_keys }
    structure_unit_id = data[:structure_unit_id]
    existing = OrgTaxonomyLevel.where(tenant_id: ActsAsTenant.current_tenant.id, structure_unit_id:)
    existing.where.not(id: levels.pluck(:level_id)).delete_all
    existing.update_all("position = -position - 1")

    levels.each.with_index do |level, position|
      row = OrgTaxonomyLevel.find_or_initialize_by(id: level[:level_id])
      unchanged = row.persisted? && row.name == level[:name] && row.position == -position - 1
      row.assign_attributes(name: level[:name], position:, parent_level_ids: level[:parent_level_ids], top: level[:top],
                            structure_unit_id:, copied_from_level_id: level[:copied_from_level_id])
      row.effective_on = data[:effective_on] unless unchanged
      row.save!
    end
  end

  def handle_unit_created(data)
    unit = OrgUnit.find_or_initialize_by(id: data[:unit_id])
    unit.update!(
      name: data[:name],
      name_effective_on: data[:effective_on],
      parent_id: data[:parent_id],
      parent_effective_on: data[:effective_on],
      level_id: data[:level_id],
      provider: data[:provider],
      external_ref: data[:external_ref],
      created_on: data[:effective_on],
      retired_on: nil
    )
  end

  def handle_unit_succeeded(data)
    data[:predecessor_ids].product(data[:successor_ids]).each do |predecessor_id, successor_id|
      OrgUnitSuccession.find_or_create_by!(succession_id: data[:succession_id], predecessor_id:, successor_id:) do |link|
        link.effective_on = data[:effective_on]
      end
    end
  end

  def handle_level_provider_set(data)
    OrgTaxonomyLevel.find(data[:level_id]).update!(provider: data[:provider], provider_field: data[:field], provider_effective_on: data[:effective_on])
  end

  def handle_fact_provider_set(data)
    OrgFactProvider.find_or_initialize_by(fact: data[:fact])
                   .update!(provider: data[:provider], effective_on: data[:effective_on], fields: data[:fields] || {})
  end

  def handle_unit_owner_added(data)
    OrgUnitOwner.find_or_create_by!(unit_id: data[:unit_id], person_id: data[:person_id]) do |owner|
      owner.owner_since = data[:effective_on]
    end
    update_unit(data, owners_lost_on: nil)
  end

  def handle_unit_owner_removed(data)
    OrgUnitOwner.where(unit_id: data[:unit_id], person_id: data[:person_id]).delete_all
    update_unit(data, owners_lost_on: data[:effective_on]) unless OrgUnitOwner.exists?(unit_id: data[:unit_id])
  end

  # A move dated before the unit's latest one changes only its past.
  def handle_unit_moved(data)
    unit = OrgUnit.find(data[:unit_id])
    return if unit.parent_effective_on > Date.iso8601(data[:effective_on])

    unit.update!(parent_id: data[:parent_id], parent_effective_on: data[:effective_on])
  end

  def update_unit(data, **attributes)
    OrgUnit.find(data[:unit_id]).update!(attributes)
  end

  FOLDED = [ OrgGraph::Events::UnitCreated, OrgGraph::Events::UnitMoved, OrgGraph::Events::UnitKindChanged ].freeze
  WITHDRAWABLE = [ "OrgGraph::Events::UnitMoved", "OrgGraph::Events::UnitKindChanged" ].freeze
  private_constant :FOLDED, :WITHDRAWABLE

  # The stream is read only up to this event, so a rebuild refolds from what live saw.
  def refold_withdrawn(event)
    changed_back_id = event.data[:changed_back_id]
    return unless changed_back_id

    events = folded_events_through(event)
    log = events.select { WITHDRAWABLE.include?(it.event_type) }.to_h { [ it.event_id, it.data.values_at(:effective_on, :changed_back_id) ] }
    return unless log.key?(changed_back_id) && OrgGraph::Withdrawal.withdraws?(event.data[:effective_on], log.dig(changed_back_id, 0))

    roots = log.each_with_object({}) { |(id, (_on, back_id)), found| found[id] = found.fetch(back_id, id) }
    units_by_root = events.each_with_object(Hash.new { |hash, root| hash[root] = Set.new }) do |change, found|
      found[roots[change.event_id]] << change.data[:unit_id] if roots.key?(change.event_id)
    end
    units = units_by_root[roots[event.event_id]]
    chains = log.keys.group_by { roots[it] }
    touching = units_by_root.select { |_root, chain_units| chain_units.intersect?(units) }.keys
    withdrawn = touching.flat_map { OrgGraph::Withdrawal.withdrawn(chains[it].map { |id| [ id, *log[id] ] }).to_a }.to_set
    units.each { refold_unit(it, events.reject { withdrawn.include?(it.event_id) }) }
  end

  # A rebuild hands one instance every event in order, so it keeps what it has seen, once each, rather than read the
  # stream again.
  def folded_events_through(event)
    if Projections::Replayer.replay_mode?
      seen = @folded.fetch(ActsAsTenant.current_tenant.id)
      return seen.values.first(seen.keys.index(event.event_id) + 1)
    end

    Projections::Replayer.event_store.read.stream(EventStreamNaming.org_structure_stream).of_type(FOLDED).to(event.event_id).to_a << event
  end

  def remember_folded(event)
    return unless Projections::Replayer.replay_mode? && FOLDED.any? { event.is_a?(it) }

    ((@folded ||= {})[ActsAsTenant.current_tenant.id] ||= {})[event.event_id] ||= event
  end

  # Folds the unit's parent and type from its standing events, by the rules the handlers above apply.
  def refold_unit(unit_id, standing)
    unit = OrgUnit.find_by(id: unit_id)
    return unless unit

    mine = standing.select { it.data[:unit_id] == unit_id }
    created = mine.reverse.find { it.is_a?(OrgGraph::Events::UnitCreated) }
    return unless created

    parent_id, parent_on, level_id = created.data.values_at(:parent_id, :effective_on, :level_id)
    mine.drop(mine.index(created) + 1).each do |change|
      if change.is_a?(OrgGraph::Events::UnitMoved)
        next if Date.iso8601(parent_on.to_s) > Date.iso8601(change.data[:effective_on].to_s)

        parent_id, parent_on = change.data.values_at(:parent_id, :effective_on)
      else
        level_id = change.data[:level_id]
      end
    end
    unit.update!(parent_id:, parent_effective_on: parent_on, level_id:)
  end
end
