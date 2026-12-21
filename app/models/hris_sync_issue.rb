# frozen_string_literal: true

# Something an admin should settle that Espalia would not write itself, kept
# until it no longer stands.
#
# Its kinds:
# - +in_structure+: the HRIS places a unit inside a unit's own structure
#   ([#494](https://github.com/espaliahq/espalia/issues/494)), whose types aren't the HRIS's to use, so {Hris::LevelMirror}
#   leaves the unit where it was and records why. The sync owns these rows.
# - +leavings_held+: the absence brake held a sync, so nobody was marked as
#   left ({Hris::BaseAdapter::ABSENCE_BRAKE}). It names no one: one row per
#   tenant, with the brake's counts, cleared by the next sync the brake lets
#   through, an empty response when nobody is employed, or disconnecting.
# - +login_address+: a person's address changed and their login couldn't
#   move with it ({LoginFollowsAddress}). It names the login and the person by
#   id only, and stands until the login's address is its person's again.
# - +no_admin+: the tenant has members and none is an admitted admin, so no
#   one can manage it. It names nothing, one row per tenant, and stands until
#   an admitted admin exists again ({.check_no_admin}).
# - +one_admin+: the tenant has one admitted admin and other admitted members,
#   so no one else can manage it while that admin is away. It names that
#   admin's login and no unit, one row per tenant, and stands while that holds
#   ({.check_one_admin}).
# - +unrecorded_person+: a first sign-in created a person while a rebuild
#   kept the Org Graph from recording them, and an hour of tries failed
#   ({OrgGraph::RecordSignedInPersonJob}). It names the person by id. It marks
#   a gap that heals itself: the daily sweep tries again, and the row goes once
#   that job records them, or on the next try in a tenant not cut over,
#   which nothing makes so today.
# - +refused_field+: a stored level, fact or structure level field fails the
#   rule an admin's choice meets ({Hris::Field#selectable?}), so the sync
#   leaves it out of what it asks the HRIS for ({Hris::StoredFieldCheck}). It
#   names the setting, the field's id and its label, never a value, and stands
#   until a sync that reads the field list no longer refuses it.
# Nothing projects these rows.
#
class HrisSyncIssue < ApplicationRecord
  acts_as_tenant :tenant

  belongs_to :tenant

  KINDS = %w[in_structure leavings_held login_address no_admin one_admin unrecorded_person refused_field].freeze

  # What a leavings_held issue counts, and all it holds of the people held.
  HELD_COUNTS = %w[would_leave missing inactive employed].freeze

  # The facts a refused_field setting may name, as {Hris::StoredFieldCheck::Stored#setting} spells them.
  REFUSED_FACTS = { "fact:cost_centre" => "Cost centre", "fact:country" => "Site's country" }.freeze

  # An issue with the units it names, loaded for display.
  Row = Data.define(:issue, :unit, :parent, :structure_unit)

  # A login_address issue with the person it names.
  LoginRow = Data.define(:issue, :person)

  # A refused_field issue with what its setting is called.
  RefusedRow = Data.define(:issue, :setting_name)

  # @param scope [ActiveRecord::Relation] the in_structure issues to show
  # @return [Array<Row>] oldest first, each with its units, any of which may
  #   be nil once the unit is gone
  def self.rows(scope = where(kind: "in_structure"))
    issues = scope.order(:first_seen_on, :unit_id).to_a
    units = OrgUnit.where(id: issues.flat_map { [ it.unit_id, it.parent_id, it.structure_unit_id ] }.compact.uniq).index_by(&:id)
    issues.map { Row.new(issue: it, unit: units[it.unit_id], parent: units[it.parent_id], structure_unit: units[it.structure_unit_id]) }
  end

  validates :provider, :first_seen_on, :last_seen_on, presence: true
  validates :kind, inclusion: { in: KINDS }
  validates :unit_id, presence: true, if: -> { kind == "in_structure" }
  validates :user_id, :person_id, presence: true, if: -> { kind == "login_address" }
  validates :person_id, presence: true, if: -> { kind == "unrecorded_person" }
  validates :counts, presence: true, if: -> { kind == "leavings_held" }
  validates :setting, :field_id, presence: true, if: -> { kind == "refused_field" }

  # Reported to the error tracker, handled, when a tenant is first found with
  # no admitted admin. It carries no one's name; the report adds the tenant id.
  class NoAdmin < StandardError
    def initialize(message = "the tenant has admitted members and no admitted admin") = super
  end

  # Checks for a tenant with no admitted admin ({.record_no_admin}), then for
  # one with a sole admin ({.check_one_admin}). Each runs in its own savepoint
  # and reports its own error, so one failing never stops the other or fails
  # the caller, whose change has already committed. Outside a tenant it
  # raises instead, as the caller is wrong.
  #
  # @param today [Date, nil] the tenant's today when nil
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant, before reading or writing a row
  def self.check_no_admin(today: nil)
    record_no_admin(today:)
    check_one_admin(today:)
  end

  # Records the day the tenant came to have admitted members and no admitted admin,
  # or clears that once an admitted admin exists again or no admitted member is
  # left. It reports only when it first records, so a state that lasts across
  # syncs is reported once.
  #
  # It reads state alone, never what the caller just changed, under the grants
  # lock a role change writes under ({.hold_grants}), so the last of the two to
  # take it reads what the other committed.
  #
  # @param today [Date, nil] the tenant's today when nil
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant, before reading or writing a row
  def self.record_no_admin(today: nil)
    tenant = Tenant.current!
    transaction(requires_new: true) do
      hold_grants
      today ||= tenant.today
      if TenantUser.admitted.exists? && !TenantUser.admitted_admins.exists?
        issue = create_or_find_by!(kind: "no_admin") do
          it.assign_attributes(provider: "espalia", first_seen_on: today, last_seen_on: today)
        end
        if issue.previously_new_record?
          ActiveRecord.after_all_transactions_commit do
            Rails.error.report(NoAdmin.new, handled: true, context: { tenant_id: issue.tenant_id })
          end
        else
          issue.update!(last_seen_on: today)
        end
      else
        where(kind: "no_admin").delete_all
      end
    end
  rescue ActsAsTenant::Errors::NoTenantSet
    raise
  rescue => e
    Rails.error.report(e, handled: true, context: { tenant_id: tenant.id })
    nil
  end

  # Records the day the tenant came to have a sole admin with others present
  # ({TenantUser.sole_admin}), naming their login, or clears that once it no
  # longer stands. Only the check whose insert wins the tenant's one_admin
  # index, or that finds the row naming another login, tells that admin,
  # after its transaction commits. The row clears when a second admin appears
  # or no other member is left, so the admin is told each time it becomes true.
  #
  # Like {.record_no_admin}, it reads state under the grants lock and never
  # fails a caller inside a tenant.
  #
  # @param today [Date, nil] the tenant's today when nil
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant, before reading or writing a row
  def self.check_one_admin(today: nil)
    tenant = Tenant.current!
    transaction(requires_new: true) do
      hold_grants
      today ||= tenant.today
      if (sole = TenantUser.sole_admin)
        issue = create_or_find_by!(kind: "one_admin") do
          it.assign_attributes(provider: "espalia", user_id: sole.user_id, first_seen_on: today, last_seen_on: today)
        end
        if issue.previously_new_record? || issue.user_id != sole.user_id
          issue.update!(user_id: sole.user_id, first_seen_on: today, last_seen_on: today) unless issue.previously_new_record?
          ActiveRecord.after_all_transactions_commit { tell_sole_admin(sole.user_id, issue.tenant_id) }
        else
          issue.update!(last_seen_on: today)
        end
      else
        where(kind: "one_admin").delete_all
      end
    end
  rescue ActsAsTenant::Errors::NoTenantSet
    raise
  rescue => e
    Rails.error.report(e, handled: true, context: { tenant_id: tenant.id })
    nil
  end

  # Keep this the first statement of each check's transaction. A role change
  # writes under the grants lock, so a check holding it reads admins no role
  # change is midway through changing; any read before it could act on admins
  # already gone. Taken inside the check's savepoint, a lock error rolls back
  # only the check. Re-entrant: a caller already holding it is not blocked.
  def self.hold_grants = AccountGrants::Repository.new.hold
  private_class_method :hold_grants

  # @param user_id [String, nil] the sole admin's login
  # @param tenant_id [String]
  # @return [void]
  def self.tell_sole_admin(user_id, tenant_id)
    user = User.find_by(id: user_id) if user_id
    return unless user

    SoleAdminNotifier.with(tenant_id:, tenant_name: Tenant.find(tenant_id).name).deliver(user)
  rescue => e
    Rails.error.report(e, handled: true, context: { tenant_id: })
  end
  private_class_method :tell_sole_admin

  # The login_address issues still standing: the login is still linked here to
  # the person the issue names, and its address isn't that person's.
  #
  # @return [Array<LoginRow>] oldest first
  def self.login_rows
    issues = where(kind: "login_address")
      .joins("JOIN tenant_users ON tenant_users.tenant_id = hris_sync_issues.tenant_id " \
             "AND tenant_users.user_id = hris_sync_issues.user_id AND tenant_users.person_id = hris_sync_issues.person_id")
      .joins("JOIN users ON users.id = hris_sync_issues.user_id")
      .joins("JOIN people ON people.id = hris_sync_issues.person_id AND people.forgotten_at IS NULL")
      .where("lower(people.email) IS DISTINCT FROM users.email")
      .order(:first_seen_on, :person_id).to_a
    people = Person.where(id: issues.map(&:person_id)).index_by(&:id)
    issues.map { LoginRow.new(issue: it, person: people[it.person_id]) }
  end

  # Records, or sees again, a login whose address isn't its person's here.
  #
  # @param user_id [String]
  # @param person_id [String] the person the login is linked to here
  # @param provider [String]
  # @param today [Date]
  # @return [void]
  def self.record_login_address(user_id:, person_id:, provider:, today: ActsAsTenant.current_tenant.today)
    issue = find_or_initialize_by(kind: "login_address", user_id:)
    issue.first_seen_on = today if issue.new_record? || issue.person_id != person_id
    issue.update!(person_id:, provider:, last_seen_on: today)
  end

  # @return [HrisSyncIssue, nil] the current tenant's leavings_held issue
  def self.leavings_held = find_by(kind: "leavings_held")

  # Records, or sees again, a sync the absence brake held, by counts alone.
  #
  # @param provider [String]
  # @param would_leave [Integer] the employed people the sync would have left
  # @param missing [Integer] of those, the ones the response no longer held
  # @param inactive [Integer] of those, the ones it marked inactive
  # @param employed [Integer] the employed people the brake weighed them against
  # @param today [Date, nil] the tenant's today when nil
  # @return [HrisSyncIssue]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.record_leavings_held(provider:, would_leave:, missing:, inactive:, employed:, today: nil)
    tenant = Tenant.current!
    today ||= tenant.today
    counts = { "would_leave" => would_leave, "missing" => missing, "inactive" => inactive, "employed" => employed }
    issue = create_or_find_by!(kind: "leavings_held") do
      it.assign_attributes(provider:, counts:, first_seen_on: today, last_seen_on: today)
    end
    issue.update!(provider:, counts:, last_seen_on: today) unless issue.previously_new_record?
    issue
  end

  # Clears the current tenant's leavings_held issue, once nothing is held: a
  # sync that writes its leavings, or the HRIS disconnected.
  #
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.clear_leavings_held
    where(tenant: Tenant.current!, kind: "leavings_held").delete_all
  end

  # What a leavings_held issue tells an admin: what the brake held, who keeps
  # access while it holds, and what to do.
  #
  # @return [String]
  def leavings_held_message
    "Since #{first_seen_on.strftime('%-d %b %Y')}, each HRIS sync has marked nobody as left: #{held_counts_sentence} " \
      "Anyone who has really left keeps their access until a sync lets the leavings through. Last held on " \
      "#{last_seen_on.strftime('%-d %b %Y')}. If this is a real change, contact support."
  end

  # Records, or sees again, a person the Org Graph never recorded.
  #
  # @param person_id [String]
  # @param today [Date]
  # @return [void]
  def self.record_unrecorded_person(person_id:, today: ActsAsTenant.current_tenant.today)
    issue = find_or_initialize_by(kind: "unrecorded_person", person_id:)
    issue.first_seen_on ||= today
    issue.update!(provider: "espalia", last_seen_on: today)
  end

  # @param person_id [String] a person the Org Graph has now recorded, or one
  #   it will not record because the tenant is not cut over
  # @return [void]
  def self.remove_unrecorded_person(person_id)
    where(kind: "unrecorded_person", person_id:).delete_all
  end

  # Removes the login_address issues naming a person or a login, in every
  # tenant, so none outlives what it names.
  #
  # @param person_id [String, nil]
  # @param user_id [String, nil]
  # @return [void]
  # @raise [ArgumentError] unless exactly one of the two is given
  def self.remove_login_rows(person_id: nil, user_id: nil)
    named = { person_id:, user_id: }.compact
    raise ArgumentError, "name a person or a login, not both or neither" unless named.one?

    unscoped.where(kind: "login_address", **named).delete_all
  end

  # The refused_field issues, each with its setting's name.
  #
  # @return [Array<RefusedRow>] oldest first
  def self.refused_rows
    issues = where(kind: "refused_field").order(:first_seen_on, :setting).to_a
    levels = OrgTaxonomyLevel.where(id: issues.filter_map { it.setting.delete_prefix("level:") if it.setting.start_with?("level:") })
      .index_by(&:id)
    issues.map { RefusedRow.new(issue: it, setting_name: refused_setting_name(it.setting, levels)) }
  end

  # @param setting [String]
  # @param levels [Hash{String => OrgTaxonomyLevel}]
  # @return [String]
  def self.refused_setting_name(setting, levels)
    return "Level" if setting == "level_field"
    return REFUSED_FACTS.fetch(setting, setting) unless setting.start_with?("level:")

    level = levels[setting.delete_prefix("level:")]
    level ? "Structure level: #{level.name}" : "A structure level no longer held"
  end
  private_class_method :refused_setting_name

  # Replaces the refused_field issues with the ones a sync found, keeping the
  # day each was first seen, so a field no longer refused, or no longer
  # stored, loses its issue.
  #
  # @param provider [String]
  # @param refused [Array<Hris::StoredFieldCheck::Refused>]
  # @param today [Date]
  # @param keep_levels [Boolean] true when the sync read no structure level,
  #   so their issues stand as they were
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] with no current tenant, where
  #   it would replace every tenant's issues
  def self.replace_refused_fields(provider:, refused:, today:, keep_levels: false)
    raise ActsAsTenant::Errors::NoTenantSet unless ActsAsTenant.current_tenant

    by_setting = refused.index_by(&:setting)
    existing = where(kind: "refused_field").index_by(&:setting)
    existing.each do |setting, issue|
      issue.destroy! unless by_setting.key?(setting) || (keep_levels && setting.start_with?("level:"))
    end
    by_setting.each do |setting, found|
      issue = existing[setting] || new(kind: "refused_field", setting:, first_seen_on: today)
      issue.first_seen_on = today if issue.field_id && issue.field_id != found.field_id
      issue.update!(provider:, field_id: found.field_id, field_label: found.field&.name, last_seen_on: today)
    end
  end

  # Replaces the in-structure issues for the units a sync read: the ones it
  # reported stay or start, keeping the day each was first seen, and the
  # rest go.
  #
  # @param provider [String]
  # @param unit_ids [Array<String>] every unit at the levels the sync read
  # @param reported [Array<Hash>] the result's :units_in_structures
  # @param today [Date]
  # @return [void]
  def self.replace_in_structure(provider:, unit_ids:, reported:, today:)
    by_unit = reported.index_by { it[:unit_id] }
    existing = where(kind: "in_structure", unit_id: unit_ids | by_unit.keys).index_by(&:unit_id)
    existing.each { |unit_id, issue| issue.destroy! unless by_unit.key?(unit_id) }
    by_unit.each do |unit_id, issue|
      (existing[unit_id] || new(kind: "in_structure", unit_id:, first_seen_on: today))
        .update!(provider:, parent_id: issue[:parent_id], structure_unit_id: issue[:structure_unit_id], last_seen_on: today)
    end
  end

  private

  def held_counts_sentence
    would_leave, missing, inactive, employed = counts.values_at(*HELD_COUNTS)
    provider_label = HrisConfig.provider_label(provider)
    return "#{provider_label} returned none of the #{employed} employed people." if missing == employed

    "#{would_leave} of #{employed} employed people would have left at once (#{missing} missing from #{provider_label}, " \
      "#{inactive} marked inactive), more than the sync lets go in one run."
  end
end
