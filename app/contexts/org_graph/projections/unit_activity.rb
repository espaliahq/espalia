# frozen_string_literal: true

# Synchronous projection of each unit's activity: the changes to the unit
# itself and to its memberships, from the structure and person streams. A
# unit's own structure (#494), declared, edited or withdrawn, is an entry in
# the declaring unit; the top structure belongs to no unit and has none.
# Org Graph editor grants, from the TenantAccountGrants stream, and a leaving or
# return someone marked in Espalia are entries of the whole organisation: they
# belong to no unit. A leaving or return a provider supplied has no entry. A
# corrected return keeps the date it replaced only when that return has an
# entry of its own, and loses it once the person is forgotten.
#
# Writes `org_unit_activities`, and nothing else writes it. Rows are only ever
# added, except that an entry someone changes back is marked with the change
# that undid it. Entries sort by the event's global position, so they keep the
# order the Org Graph learned them in. A membership's earlier terms come from
# this projection's own rows, so a rebuild reads them as they stood.
#
class OrgGraph::Projections::UnitActivity
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/unit_activity"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  CODE_VERSION = 4

  ACTOR_KEYS = %i[created_by_id renamed_by_id moved_by_id retired_by_id stated_by_id added_by_id removed_by_id
                  set_by_id ended_by_id handed_over_by_id kind_changed_by_id defined_by_id marked_by_id reinstated_by_id].freeze
  # A grant's actor with no person here; PersonLeft's marked_by_user_id is not read yet.
  ACTOR_USER_KEYS = %i[added_by_user_id removed_by_user_id].freeze
  private_constant :ACTOR_KEYS, :ACTOR_USER_KEYS

  # @return [Array<Class>]
  def self.handled_events
    [
      OrgGraph::Events::UnitCreated, OrgGraph::Events::UnitRenamed, OrgGraph::Events::UnitMoved,
      OrgGraph::Events::UnitRetired, OrgGraph::Events::UnitReinstated, OrgGraph::Events::UnitSucceeded, OrgGraph::Events::UnitOwnerAdded,
      OrgGraph::Events::UnitOwnerRemoved, OrgGraph::Events::MembershipSet, OrgGraph::Events::MembershipEnded,
      OrgGraph::Events::MembershipMoved, OrgGraph::Events::UnitHandedOver, OrgGraph::Events::UnitKindChanged,
      OrgGraph::Events::TaxonomyDefined, AccountGrants::Events::OrgGraphEditorAdded,
      AccountGrants::Events::OrgGraphEditorRemoved, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned,
      OrgGraph::Events::MembershipEndMoved, OrgGraph::Events::PersonForgotten
    ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { OrgUnitActivity.where(tenant_id: tenant.id).delete_all }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      position = Projections::Replayer.event_store.global_position(event.event_id)
      entries(event, event.data, position).each { |unit_id, attributes| record(event, position, unit_id, attributes) }
      mark_changed_back(event)
      drop_replaced_returns(event.data[:person_id]) if event.is_a?(OrgGraph::Events::PersonForgotten)
    end
  end

  private

  def entries(event, data, position)
    case event
    when OrgGraph::Events::UnitCreated
      [ [ data[:unit_id], { after: data.slice(:name, :parent_id, :level_id) } ] ]
    when OrgGraph::Events::UnitRenamed
      [ [ data[:unit_id], { subject: "name", before: { name: data[:previous_name] }, after: data.slice(:name) } ] ]
    when OrgGraph::Events::UnitMoved
      [ [ data[:unit_id], { subject: "parent", before: { parent_id: data[:previous_parent_id] },
                            after: data.slice(:parent_id, :conversion) } ] ]
    when OrgGraph::Events::UnitKindChanged
      [ [ data[:unit_id], { subject: "level", before: { level_id: data[:previous_level_id] }, after: data.slice(:level_id) } ] ]
    when OrgGraph::Events::UnitRetired
      [ [ data[:unit_id], { after: data.slice(:succession_id, :successor_ids) } ] ]
    when OrgGraph::Events::UnitReinstated
      [ [ data[:unit_id], { after: { reinstated: true, **data.slice(:ends_kept, :kept_cap_ids) } } ] ]
    when OrgGraph::Events::TaxonomyDefined then structure_entries(data)
    when OrgGraph::Events::UnitSucceeded then succession_entries(data)
    when OrgGraph::Events::UnitHandedOver
      [ [ data[:unit_id], { subject: "provider", before: source(data, :previous_provider, :previous_field, :previous_external_ref),
                            after: source(data, :provider, :field, :external_ref) } ] ]
    when OrgGraph::Events::UnitOwnerAdded
      [ [ data[:unit_id], owner(data, after: { owner: true }) ] ]
    when OrgGraph::Events::UnitOwnerRemoved
      [ [ data[:unit_id], owner(data, before: { owner: true }) ] ]
    when OrgGraph::Events::MembershipSet
      [ [ data[:unit_id], membership(data, data[:unit_id], position, after: terms(data)) ] ]
    when OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved
      [ [ data[:unit_id], membership(data, data[:unit_id], position, after: nil) ] ]
    when AccountGrants::Events::OrgGraphEditorAdded
      [ [ nil, editor(data, after: { editor: true, already_held: data[:already_held] == true }) ] ]
    when AccountGrants::Events::OrgGraphEditorRemoved
      [ [ nil, editor(data, before: { editor: true }) ] ]
    when OrgGraph::Events::PersonLeft then status_entries(data)
    when OrgGraph::Events::PersonForgotten then []
    when OrgGraph::Events::PersonReturned then status_entries(data, **replaced_return(data[:replaces_return]))
    when OrgGraph::Events::MembershipMoved
      [ [ data[:from_unit_id], membership(data, data[:from_unit_id], position, after: nil, other_unit_id: data[:unit_id]) ],
        [ data[:unit_id], membership(data, data[:unit_id], position, after: terms(data), other_unit_id: data[:from_unit_id]) ] ]
    end
  end

  def structure_entries(data)
    return [] unless data[:structure_unit_id]

    [ [ data[:structure_unit_id], { subject: "structure", before: type_names(data[:previous_levels]),
                                    after: type_names(data[:levels]) } ] ]
  end

  def type_names(levels) = levels.present? ? { types: levels.pluck(:name) } : nil

  def succession_entries(data)
    after = data.slice(:predecessor_ids, :successor_ids)
    (data[:predecessor_ids] + data[:successor_ids]).uniq.map { |unit_id| [ unit_id, { after: after } ] }
  end

  # The value stays out of the feed, as a field can name people. A handover
  # written before the event named its field reads it from the unit's
  # reference, "<field path>/<value>".
  def source(data, provider, field, external_ref)
    { provider: data[provider], field: data.key?(field) ? data[field] : data[external_ref]&.split("/", 2)&.first }
  end

  def owner(data, **values)
    { subject: "owner:#{data[:person_id]}", person_id: data[:person_id], **values }
  end

  def editor(data, **values)
    { subject: "editor:#{data[:tenant_user_id]}", person_id: data[:person_id], **values }
  end

  def status_entries(data, **values)
    return [] unless marked?(data)

    [ [ nil, { subject: "status:#{data[:person_id]}", person_id: data[:person_id], **values } ] ]
  end

  def marked?(data) = data[:marked_by_id].present? || data[:marked_by_user_id].present?

  # The replaced return's date shows only where that return has an entry of its own, which already shows it.
  # One that can't be read leaves the plain return.
  def replaced_return(event_id)
    return {} unless event_id

    replaced = Projections::Replayer.event_store.read.event(event_id)&.data
    return {} unless replaced

    { before: (replaced.slice(:effective_on) if marked?(replaced)), after: { replaces_return: event_id } }
  end

  def drop_replaced_returns(person_id)
    OrgUnitActivity.where(subject: "status:#{person_id}", event_type: "PersonReturned").update_all(before: nil)
  end

  def membership(data, unit_id, position, after:, other_unit_id: nil)
    subject = "membership:#{data[:person_id]}"
    { subject:, person_id: data[:person_id], other_unit_id:, before: terms_before(unit_id, subject, position), after: }
  end

  def terms(data) = data.slice(:allocation, :role)

  def terms_before(unit_id, subject, position)
    OrgUnitActivity.where(unit_id:, subject:, position: ...position).order(position: :desc).pick(:after)
  end

  def record(event, position, unit_id, attributes)
    data = event.data
    row = OrgUnitActivity.find_or_initialize_by(event_id: event.event_id, unit_id: unit_id)
    row.id ||= OrgUnitActivity.organisation_wide_id(event.event_id) unless unit_id
    row.update!(
      event_type: event.class.name.demodulize,
      position:,
      actor_id: data.values_at(*ACTOR_KEYS).compact.first,
      actor_user_id: data.values_at(*ACTOR_USER_KEYS).compact.first,
      actor_as_platform_admin: data[:as_platform_admin] == true,
      provider: data[:provider],
      effective_on: data[:effective_on],
      learned_at: event.timestamp,
      causation_id: event.metadata[:causation_id],
      correlation_id: event.metadata[:correlation_id],
      cause_id: event.metadata[:correlation_id] || event.event_id,
      changes_back_id: data[:changed_back_id],
      plan_id: data[:plan_id],
      plan_change_id: data[:plan_change_id],
      **attributes
    )
  end

  # A retirement's change back also settles each end it held back that stayed, and each cap a correction
  # replaced, so nothing offers to change them back and the retirement reads as changed back.
  def mark_changed_back(event)
    ids = [ event.data[:changed_back_id], *event.data[:kept_cap_ids], *event.data[:superseded_cap_ids] ].compact_blank
    return if ids.empty?

    OrgUnitActivity.where(event_id: ids).update_all(changed_back_by_id: event.event_id)
  end
end
