# frozen_string_literal: true

# Erases a leaver's identifiers and records `PersonForgotten`. The one step
# in the Org Graph that cannot be undone.
#
# Each person is one transaction: the row's identifiers, their tenant
# membership's link to a login, the names notifications copied, their key
# in every plan, and the event, with the projections that handle it. A run that dies partway
# leaves each person either forgotten or untouched, and the next run takes
# whoever is still due.
#
# The row keeps a keyed digest of its external id, so a later sync can
# recognise the person without identifying them. Without the key nothing is
# forgotten.
#
# Every result is a count and person ids, never a name or an email. Anyone
# held back because they hold the tenant's only admin account is a count
# alone, as is anyone skipped because a table their forgetting feeds was
# rebuilding; they stay due for the next run.
#
# @example
#   forgetting = OrgGraph::Forgetting.new(tenant)
#   forgetting.dry_run                 # => #<data Report count=2, person_ids=[...]>
#   forgetting.forget_due              # => #<data Report count=2, person_ids=[...]>
#   forgetting.forget(person_id, requested_by: context, before_due: true)
class OrgGraph::Forgetting
  # The run's day: the tenant's, so a leaver falls due at midnight where the
  # tenant works. The leaving-date refusal reads it too, so both move together.
  #
  # @param tenant [Tenant]
  # @return [Date]
  def self.run_on(tenant) = tenant.today

  # A forgetting the guards don't allow.
  class Refused < StandardError; end

  # The person holds every admin account the tenant has, so forgetting them
  # would leave no one able to run it.
  class LastAdmin < Refused
    # @param msg [String] what to tell the admin who asked
    def initialize(msg = "This person holds the organisation's only admin account. " \
                         "Make someone else an admin, then forget them.")
      super
    end
  end

  # The tenant turned scheduled forgetting off while a scheduled run was going.
  class ScheduleTurnedOff < StandardError; end

  # The grants lock found an account linked to the person, or one carrying
  # their address, that the erase had not locked. The erase rolls back rather than lock it out of order.
  class AccountsChanged < Refused
    # @param msg [String] what to tell the operator who ran it
    def initialize(msg = "This person's accounts changed while they were being forgotten. " \
                         "Nothing was erased; run it again.")
      super
    end
  end

  # The digest key is missing, so nobody can be forgotten, and a sync can't
  # recognise anyone already forgotten.
  class KeyMissing < StandardError
    def initialize(msg = "The Org Graph forgetting key is not set: set credentials org_graph.forgetting_key " \
                         "or ORG_GRAPH_FORGETTING_KEY")
      super
    end
  end

  # Who a run would forget, or did.
  #
  # @!attribute count [Integer]
  # @!attribute person_ids [Array<String>]
  # @!attribute held_back [Integer] how many are due but hold the only admin account
  # @!attribute skipped [Integer] how many were due but refused while a table rebuilt
  Report = Data.define(:count, :person_ids, :retention_years, :held_back, :skipped, :moved_earlier) do
    def self.of(person_ids, retention_years: nil, held_back: 0, skipped: 0, moved_earlier: [])
      new(count: person_ids.size, person_ids:, retention_years:, held_back:, skipped:, moved_earlier:)
    end

    def initialize(count:, person_ids:, retention_years: nil, held_back: 0, skipped: 0, moved_earlier: []) = super
  end

  # Notification params that copy a person's name by value, each beside the
  # param that holds that person's id. Notifications written before 8.2 have
  # only the name.
  NAME_PARAMS = { "actor_name" => "actor_id", "assessee_name" => "assessee_id", "author_name" => "author_id",
                  "decliner_name" => "decliner_id", "requested_by_name" => "requested_by_id",
                  "requester_name" => "requester_id", "responder_name" => "responder_id",
                  "started_by_name" => "started_by_id", "feedback_author_name" => "feedback_author_id" }.freeze
  NAME_LIST_PARAMS = { "skipped_names" => "skipped_ids" }.freeze
  # A comment notification's context opens "<name>'s feedback" when the
  # thread hangs off someone's evidence.
  FEEDBACK_CONTEXT = "'s feedback"

  # Removes the manager a stored HiBob payload names, in both its shapes.
  WITHOUT_REPORTS_TO = "hris_raw_data = hris_raw_data #- '{work,reportsTo}' #- '{humanReadable,work,reportsTo}'"

  # @return [String, nil]
  def self.key
    Rails.application.credentials.dig(:org_graph, :forgetting_key).presence || ENV["ORG_GRAPH_FORGETTING_KEY"].presence
  end

  # @raise [KeyMissing]
  def self.key! = key || raise(KeyMissing)

  # Drops the names of forgotten people from a notification about to be
  # written. Waits on an erasure in flight in its tenant, which holds the
  # lock exclusively until it commits, so a notification built from a name
  # read before the erasure can't land after its scrub with the name.
  #
  # @param params [Hash] the notification's params, changed in place
  # @return [Hash]
  def self.without_forgotten_names(params)
    tenant = hold_off_erasure(params[:tenant_id])
    ids = named_ids(params)
    return params if tenant.nil? || ids.empty?

    forgotten = Person.unscoped.where(tenant_id: tenant.id, id: ids).where.not(forgotten_at: nil).pluck(:id)
    forgotten.empty? ? params : drop_names(params, forgotten.to_set)
  end

  # Keeps a notification from reaching a login whose membership in its
  # tenant was forgotten: erasure unlinks the login, so it is no longer a
  # member there. Waits on an erasure in flight, as above.
  #
  # @param tenant_id [String, nil]
  # @param recipients [Array, Object]
  # @return [Array]
  def self.without_former_members(tenant_id, recipients)
    recipients = Array.wrap(recipients)
    tenant = hold_off_erasure(tenant_id)
    users = recipients.select { it.is_a?(User) }
    return recipients if tenant.nil? || users.empty?

    members = TenantUser.unscoped.where(tenant_id: tenant.id, user_id: users.map(&:id), forgotten_at: nil).pluck(:user_id).to_set
    recipients.reject { it.is_a?(User) && !members.include?(it.id) }
  end

  # Waits on an erasure of the tenant in flight, then holds one off until the
  # transaction ends. A caller that also locks a row an erasure writes takes
  # this first, as an erasure takes it before that row.
  #
  # @param tenant_id [String, nil]
  # @return [Tenant, nil] nil, holding nothing, when no such tenant exists
  def self.hold_off_erasure(tenant_id)
    tenant = tenant_id.presence && Tenant.find_by(id: tenant_id)
    return if tenant.nil?

    Person.connection.select_value(
      Person.sanitize_sql_array([ "SELECT 1 FROM pg_advisory_xact_lock_shared(?)", OrgGraph::PeopleCutover.lock_key(tenant) ])
    )
    tenant
  end

  def self.named_ids(params)
    (NAME_PARAMS.values.map { params[it.to_sym] } +
      NAME_LIST_PARAMS.values.flat_map { Array(params[it.to_sym]) } +
      [ params[:feedback_author_id] ]).compact_blank.map(&:to_s).uniq
  end

  def self.drop_names(params, forgotten)
    feedback = "#{params[:feedback_author_name]}#{FEEDBACK_CONTEXT}"
    if forgotten.include?(params[:feedback_author_id].to_s) && params[:feedback_author_name].present? &&
       params[:context].to_s.start_with?(feedback)
      params[:context] = Person::FORMER_MEMBER + FEEDBACK_CONTEXT + params[:context].to_s.delete_prefix(feedback)
    end
    NAME_PARAMS.each { |name_key, id_key| params[name_key.to_sym] = nil if forgotten.include?(params[id_key.to_sym].to_s) }
    NAME_LIST_PARAMS.each do |names_key, ids_key|
      next unless params[ids_key.to_sym].is_a?(Array)

      kept = params[ids_key.to_sym].each_with_index.reject { |id, _| forgotten.include?(id.to_s) }
      params[names_key.to_sym] = kept.map { |_, at| Array(params[names_key.to_sym])[at] } if params.key?(names_key.to_sym)
      params[ids_key.to_sym] = kept.map(&:first)
    end
    params
  end
  private_class_method :named_ids, :drop_names

  # @param tenant [Tenant]
  # @param source [String] the HRIS the id comes from
  # @param external_id [String]
  # @return [String] what a forgotten row keeps of its external id
  # @raise [KeyMissing]
  def self.digest(tenant, source, external_id)
    OpenSSL::HMAC.hexdigest("SHA256", key!, "#{tenant.id}:#{source}:#{external_id}")
  end

  # @param tenant [Tenant]
  # @param hris [#active_external_ids, nil] the tenant's HRIS, or nil when it has none
  def initialize(tenant, hris: default_hris(tenant))
    @tenant = tenant
    @hris = hris
  end

  # Who {#forget_due} would forget today, after the same HRIS check. The
  # period is read once, before the HRIS is asked, and reported with them.
  # It takes them in the same order, so it holds back the same admins. With
  # `moved_earlier: true`, those whose leaving date was last moved earlier in
  # Espalia are listed with the date it was moved from, since the move may be
  # what made them due.
  #
  # @param on [Date]
  # @param moved_earlier [Boolean] whether to read History for moved leaving dates
  # @return [Report] with the retention_years that chose them, and moved_earlier
  #   as `{ person_id:, left_on:, moved_from: }`, in the order they would go, or
  #   nil while History is rebuilt
  # @raise [Hris::Hibob::Errors::Error] and the like, when the HRIS can't be reached
  def dry_run(on: self.class.run_on(@tenant), moved_earlier: false)
    years = TenantRetentionSetting.period(@tenant)
    due = within_tenant { OrgLeaver.due_to_be_forgotten(@tenant, on:, retention_years: years) }
    forgotten, held_back = without_the_last_admin(candidate_ids(due))
    Report.of(forgotten, retention_years: years, held_back:,
                         moved_earlier: moved_earlier ? moved_earlier_among(forgotten) : [])
  end

  # Forgets every leaver whose retention period has ended and whom the HRIS
  # doesn't show as employed or starting again. Each person is checked again
  # against the tenant's settings as they stand when their turn comes, so a
  # longer retention period spares them, and a scheduled run stops once the
  # schedule is off. A person refused while a table rebuilds is skipped and
  # counted, and the run goes on to the next.
  #
  # @param on [Date]
  # @param scheduled [Boolean] whether the daily schedule is running this
  # @return [Report] who was forgotten
  # @raise [KeyMissing] before anything is erased
  def forget_due(on: self.class.run_on(@tenant), scheduled: false)
    self.class.key!
    forgotten = []
    held_back = skipped = 0
    candidates(on).each do |person_id|
      case erase_due(person_id, on:, scheduled:)
      when true then forgotten << person_id
      when :held_back then held_back += 1
      when :skipped then skipped += 1
      end
    end
    Report.of(forgotten, held_back:, skipped:)
  rescue ScheduleTurnedOff
    Report.of(forgotten, held_back:, skipped:)
  end

  # Forgets one leaver at a tenant admin's request. A leaver not yet due is
  # refused unless the admin says so with `before_due`, and the event names
  # them either way.
  #
  # @param person_id [String]
  # @param requested_by [AuthorizationContext] the admin asking
  # @param before_due [Boolean] whether to forget a leaver whose period hasn't ended
  # @param on [Date]
  # @return [Boolean] whether this call forgot them; false when they already were
  # @raise [Pundit::NotAuthorizedError] unless the requester is a tenant admin
  # @raise [Refused] for anyone not due without `before_due`, or whom the HRIS
  #   still employs, and for a requester with no tenant membership to record
  # @raise [LastAdmin] when they hold the tenant's only admin account
  # @raise [AccountsChanged] when an account was linked to them during the erase
  # @raise [KeyMissing]
  def forget(person_id, requested_by:, before_due: false, on: self.class.run_on(@tenant))
    self.class.key!
    raise Pundit::NotAuthorizedError, "Only a tenant admin can forget a person" unless
      TenantPolicy.new(requested_by, @tenant).forget_person?
    requested_by_id = requested_by.tenant_user&.id
    raise Refused, "The request must come from a tenant member, so the event can name who asked" unless requested_by_id
    return false if within_tenant { Person.find(person_id).forgotten? }

    due = within_tenant { OrgLeaver.due_to_be_forgotten(@tenant, on:) }.include?(person_id)
    raise Refused, "This person is not due to be forgotten; say before_due to forget them now" unless due || before_due
    raise Refused, "The HRIS still shows this person as employed or starting" unless candidate_ids([ person_id ]).any?

    erase(person_id, on:, reason: due ? "retention" : "request", requested_by_id:)
  end

  private

  def default_hris(tenant)
    Hris::BaseAdapter.for(tenant) if tenant.hris_config.connected?(tenant)
  end

  def within_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def candidates(on)
    candidate_ids(within_tenant { OrgLeaver.due_to_be_forgotten(@tenant, on:) })
  end

  # A History rebuild leaves the count standing, so nil says the moved dates
  # couldn't be checked rather than that none was moved.
  def moved_earlier_among(person_ids)
    within_tenant do
      moved = OrgLeaver.moved_earlier(person_ids)
      left_on = OrgLeaver.where(person_id: moved.keys).pluck(:person_id, :left_on).to_h
      person_ids.filter_map do |person_id|
        { person_id:, left_on: left_on[person_id], moved_from: moved[person_id] } if moved.key?(person_id)
      end
    end
  rescue ProjectionVersion::Rebuilding
    nil
  end

  # A rehire whose start is still ahead has no `PersonReturned` yet, so they
  # stay on the due list. The HRIS still holding them active keeps them.
  def candidate_ids(person_ids)
    held = within_tenant { Person.where(id: person_ids).where.not(external_id: nil).pluck(:id, :external_id).to_h }
    return person_ids if held.empty? || @hris.nil?

    active = @hris.active_external_ids.to_set
    person_ids.reject { |person_id| active.include?(held[person_id]) }
  end

  # One person who can't be forgotten must not hold up those due after them.
  def erase_due(person_id, on:, scheduled:)
    erase(person_id, on:, reason: "retention", scheduled:)
  rescue ScheduleTurnedOff
    raise
  rescue LastAdmin
    :held_back
  rescue ProjectionVersion::Rebuilding
    :skipped
  rescue => e
    Rails.error.report(e, context: { tenant_id: @tenant.id, person_id: })
    Rails.logger.error("[OrgGraph::Forgetting] tenant=#{@tenant.id} person=#{person_id} failed: #{e.class}")
    false
  end

  # The settings' lock is held shared, then the tenant row under a share
  # lock, so neither the retention period nor the schedule can change until
  # this person is done. A command takes them in the same order. The previous
  # release, while it still serves, changes the row alone, so the row stays
  # locked though only the settings are read.
  #
  # Lock order, as everywhere ({OrgGraph::Repository#lock_structure}): the
  # cut-over key, the settings, the Org Graph structure, the tenant row, the
  # person (their stream, then their row), their logins, then the grants lock
  # and only after it the person's tenant_users rows. An erase shares the
  # first four, and takes the plan keys between the logins and the grants
  # lock. Every write to a person's facts takes the structure and their
  # stream before it writes their row, so it and an erase wait on each other
  # in that order. The structure is held until this person is done, so a
  # structure command waits for them; {#forget_due} commits each person
  # before the next.
  # A link, a role change and a sign-in take the grants lock before any
  # tenant_users row, so none waits on an erase in a cycle.
  # Provisioning takes the person's row, then the account, then the grants
  # lock, so the accounts come before the grants lock here too. The grants
  # lock comes last, so an erase holds it only for the unlink and the commit.
  # A suggestion write holds the person's row key-share before its own locks
  # (PersonDevelopment::SuggestionWrites). The erase's PersonForgotten event
  # closes the person's pending suggestion rows after the person's row,
  # still inside this transaction, and no suggestion command reaches those rows
  # without first waiting on the person's row. A framework publish re-keys the
  # rows without it; should the two deadlock, Postgres cancels one, and its
  # whole transaction rolls back.
  # The same event closes each pending request to the person on the stream
  # of the person it's about (PersonDevelopment::SyncHandlers::ForgottenRequesteeSync):
  # that person's row FOR KEY SHARE, then their stream, after the forgotten
  # person's row and before the plan keys. A new request or an answer takes
  # the person asked's row FOR KEY SHARE, and a request its requester's,
  # before the subject's, the same order, so it waits for the erase, or
  # commits first and the erase finds the request settled or closes it.
  # Two people each the subject of a pending request to the other, forgotten
  # at once by #forget and #forget_due, can deadlock here; Postgres cancels
  # one erase and rolls it back whole. A close that loses its append three
  # times raises and rolls the erase back too. #forget_due reports either and
  # leaves them due for the next run; #forget raises it to the admin's task.
  def erase(person_id, on:, reason:, requested_by_id: nil, scheduled: false)
    within_tenant do
      Person.transaction do
        hold_off_syncs
        TenantSettings::Repository.new.hold_shared
        OrgGraph::Repository.new.lock_structure(shared: true)
        Tenant.lock("FOR SHARE").find(@tenant.id)
        raise ScheduleTurnedOff if scheduled && !TenantRetentionSetting.scheduled?(@tenant)
        OrgGraph::Repository.new.lock_person(person_id)
        person = Person.lock.find(person_id)
        next false if person.forgotten?
        if reason == "retention" && !due?(person_id, on)
          raise Refused, "This person is no longer due to be forgotten" if requested_by_id

          next false
        end
        raise LastAdmin if holds_every_admin?(TenantUser.where(person_id:).pluck(:id), admitted_admins)

        logins = lock_logins(person)
        scrub_notifications(person.id, person.name)
        drop_notifications_to(person)
        scrub_exchange_ledger(person.email)
        scrub_reports_raw_data(person.external_id)
        AuditMetadata.wrap_event_store do
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .forget_person(person_id, effective_on: on, reason:,
                                      retention_years: TenantRetentionSetting.period(@tenant),
                                      requested_by_id:)
        end
        PlanKeyStore.new.destroy_person(person.id)
        erase_identifiers(person, logins)
        true
      end
    end
  end

  # The check {#erase_identifiers} makes, taken in order as {#forget_due}
  # takes them: each person forgotten takes their accounts out of the count.
  def without_the_last_admin(person_ids)
    within_tenant do
      admins = admitted_admins
      accounts = TenantUser.reaching(person_ids).group_by(&:first)
      held_back = 0
      forgotten = person_ids.select do |person_id|
        theirs = accounts.fetch(person_id, []).map(&:last)
        if holds_every_admin?(theirs, admins)
          held_back += 1
          next false
        end

        admins -= theirs
        true
      end
      [ forgotten, held_back ]
    end
  end

  # Read from the table, unlocked, so a held-back leaver costs no erase.
  # AccountGrants::CommandHandler#unlink_forgotten counts again under the
  # grants lock and decides.
  def holds_every_admin?(theirs, admins) = admins.any? && (admins - theirs).empty?

  # Would forgetting them leave the tenant no admin who can act? Only admitted
  # admins count, as AccountGrants counts them.
  def admitted_admins = TenantUser.admitted_admins.pluck(:id)

  def due?(person_id, on)
    cutoff = TenantRetentionSetting.forget_left_on_or_before(@tenant, on)
    cutoff.present? && OrgLeaver.where(tenant: @tenant, person_id:, left_on: ..cutoff).exists?
  end

  # Every HRIS sync holds this lock shared for its whole run, and checks once
  # at its start whether anyone is forgotten. Taken before any row lock, so it
  # waits for a running sync and never deadlocks with one.
  def hold_off_syncs
    Person.connection.select_value(
      Person.sanitize_sql_array([ "SELECT 1 FROM pg_advisory_xact_lock(?)", OrgGraph::PeopleCutover.lock_key(@tenant) ])
    )
  end

  # A person's link can't change while their row is held, so these are the
  # logins the grants lock will unlink, with those
  # {PersonlessMemberships#end!} ends: carrying their address or tied to them,
  # so no live login stays paired with a former member. A link only the stream
  # holds is unlinked as forgotten, which ties its membership to them, so its
  # login is locked too.
  def lock_logins(person)
    linked = TenantUser.where(person_id: person.id)
      .or(TenantUser.where(id: AccountGrants::Repository.new.load_grants.accounts_of(person.id)))
    User.where(id: linked.where.not(user_id: nil).select(:user_id))
      .or(User.where(id: personless.carrying(person.email, tied_to: person.id).select(:user_id)))
      .order(:id).lock(User::CREDENTIALS_LOCK).to_a
  end

  def personless = @personless ||= PersonlessMemberships.new(@tenant)

  def erase_identifiers(person, locked)
    now = Time.current
    address = person.email
    digest = self.class.digest(@tenant, person.hris_source, person.external_id) if person.external_id.present?
    person.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, hris_raw_data: nil,
                          forgotten_external_id_digest: digest, forgotten_at: now, updated_at: now)
    HrisSyncIssue.remove_login_rows(person_id: person.id)
    HrisSyncIssue.clear_leaving_date_held(person.id)
    accounts = AuditMetadata.wrap_event_store { AccountGrants::CommandHandler.new.unlink_forgotten(person.id) }
    logins = TenantUser.where(id: accounts).where.not(user_id: nil).pluck(:user_id)
    raise AccountsChanged unless (logins - locked.map(&:id)).empty?

    TenantUser.where(id: accounts).update_all(user_id: nil, slack_user_id: nil, forgotten_at: now, updated_at: now)
    locked.select { logins.include?(it.id) }.each { personless.close_login(it) }
    personless.end!(address, locked, tied_to: person.id, now:)
    ActiveRecord.after_all_transactions_commit { ApplicationCable::Connection.disconnect_nonmembers(logins) }
  rescue PersonlessMemberships::LoginAppeared
    raise AccountsChanged
  rescue AccountGrants::Aggregate::LastAdmin
    # Raised inside erase's transaction, so it rolls back everything before
    # it: the scrubs, the events, the plan keys and the role reconcile.
    raise LastAdmin
  end

  # Their own inbox in this tenant, and that of each login with no person that
  # carries their address or is tied to them, read before the address is
  # erased. A login still a member elsewhere keeps working, so notifications
  # would otherwise tie it to the former member.
  def drop_notifications_to(person)
    user_ids = TenantUser.where(person_id: person.id).where.not(user_id: nil).pluck(:user_id) +
               personless.carrying(person.email, tied_to: person.id).pluck(:user_id)
    Noticed::Notification.where(recipient_type: "User", recipient_id: user_ids)
      .where(event_id: tenant_events.select(:id)).delete_all
  end

  # A skipped feedback-exchange record is kept whole to be retried, people's
  # emails and names included. Without it the row is never retried.
  def scrub_exchange_ledger(email)
    return if email.blank?

    FeedbackExchangeImport.where(tenant: @tenant).where.not(record: nil)
      .where("LOWER(record->'recipient'->>'email') = :email OR LOWER(record->'author'->>'email') = :email",
             email: email.downcase)
      .update_all(record: nil, updated_at: Time.current)
  end

  # A report's stored HiBob payload names their manager under `reportsTo`.
  # The sync reads the manager from the live response, never from here.
  def scrub_reports_raw_data(external_id)
    return if external_id.blank?

    Person.where("hris_raw_data #>> '{work,reportsTo,id}' = ?", external_id.to_s)
      .update_all(OrgGraph::Forgetting::WITHOUT_REPORTS_TO)
  end

  def tenant_events = Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id)

  # A notification names a person beside their id, so the scrub matches the
  # id. One written before 8.2 holds only the name, so there the match is on
  # the name within the tenant, and a namesake loses theirs too.
  def scrub_notifications(person_id, name)
    scrub_feedback_contexts(person_id, name)
    ids = tenant_events.where(notification_matches(person_id, name).join(" OR ")).pluck(:id)
    return if ids.empty?

    events = Noticed::Event.where(id: ids)
    NAME_PARAMS.each do |name_key, id_key|
      events.where(by_id(id_key, person_id)).or(events.where(legacy_name(name_key, id_key, name)))
        .update_all([ "params = jsonb_set(params, ARRAY[?], 'null'::jsonb)", name_key ])
    end
    NAME_LIST_PARAMS.each do |names_key, ids_key|
      events.where(listed_id(ids_key, person_id)).update_all(without_listed(names_key, ids_key, person_id))
      events.where(legacy_listed_name(names_key, ids_key, name))
        .update_all([ "params = jsonb_set(params, ARRAY[?], (params->?) - ?)", names_key, names_key, name ])
    end
  end

  # Cuts the opening by the length of the name it carries, never at the first
  # "'s feedback", which a name can contain.
  def scrub_feedback_contexts(person_id, name)
    former = Person::FORMER_MEMBER + FEEDBACK_CONTEXT
    tenant_events
      .where("params->>'feedback_author_id' = ? AND starts_with(params->>'context', (params->>'feedback_author_name') || ?)",
             person_id, FEEDBACK_CONTEXT)
      .update_all(sql(<<~SQL.squish, former, FEEDBACK_CONTEXT))
        params = jsonb_set(params, '{context}', to_jsonb(? ||
          substr(params->>'context', char_length(params->>'feedback_author_name') + char_length(?) + 1)))
      SQL
    return if name.blank?

    tenant_events
      .where("NOT jsonb_exists(params, 'feedback_author_id') AND starts_with(params->>'context', ?)", name + FEEDBACK_CONTEXT)
      .update_all(sql(<<~SQL.squish, former, name + FEEDBACK_CONTEXT))
        params = jsonb_set(params, '{context}', to_jsonb(? || substr(params->>'context', char_length(?) + 1)))
      SQL
  end

  def notification_matches(person_id, name)
    NAME_PARAMS.flat_map { |name_key, id_key| [ by_id(id_key, person_id), legacy_name(name_key, id_key, name) ] } +
      NAME_LIST_PARAMS.flat_map do |names_key, ids_key|
        [ listed_id(ids_key, person_id), legacy_listed_name(names_key, ids_key, name) ]
      end
  end

  def by_id(id_key, person_id) = sql("params->>? = ?", id_key, person_id)

  def legacy_name(name_key, id_key, name)
    return "FALSE" if name.blank?

    sql("NOT jsonb_exists(params, ?) AND params->>? = ?", id_key, name_key, name)
  end

  def listed_id(ids_key, person_id) = sql("jsonb_exists(params->?, ?)", ids_key, person_id)

  def legacy_listed_name(names_key, ids_key, name)
    return "FALSE" if name.blank?

    sql("NOT jsonb_exists(params, ?) AND jsonb_exists(params->?, ?)", ids_key, names_key, name)
  end

  # Drops the person's id from the list and the name at the same position.
  def without_listed(names_key, ids_key, person_id)
    sql(<<~SQL.squish, names_key, names_key, ids_key, person_id, ids_key, ids_key, person_id)
      params = jsonb_set(jsonb_set(params, ARRAY[?],
        COALESCE((SELECT jsonb_agg(listed.name ORDER BY listed.at)
                  FROM jsonb_array_elements(params->?) WITH ORDINALITY AS listed(name, at)
                  WHERE params->?->>(listed.at::int - 1) IS DISTINCT FROM ?), '[]'::jsonb)),
        ARRAY[?], (params->?) - ?)
    SQL
  end

  def sql(*args) = Noticed::Event.sanitize_sql_array(args)
end
