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
#   through (unless a sync recorded it again meanwhile), an empty response
#   when nobody is employed, or disconnecting. An
#   admin's confirmation binds to the row's id ({HrisLeavingsConfirmation}).
#   A confirmed sync that writes only some leavings leaves the row, marked
#   with that confirmation's id (+shortfall_of+), and it can't be confirmed
#   again until the next sync records it afresh.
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
# - +leaving_date_held+: the HRIS dates a person's leaving before their
#   latest return or the start that followed it, so the sync holds a later one
#   ({OrgGraph::PersonAggregate#leaving_held_from}). It names the person by
#   id, the date the HRIS sent and the date the Org Graph holds, one row per
#   person. It stands until a sync that returns the person finds the two
#   agree, through syncs that stop returning them, and goes when they are
#   forgotten or the HRIS is disconnected.
# - +leaving_unwritten+: a sync let a person's leaving through, as too few
#   left for the brake to hold or as an admin confirmed, and couldn't write it
#   while a hold stands ({Hris::BaseAdapter}). It names the person by id, one
#   row per person, and says nothing of why. The last such sync's rows replace
#   the ones before. They go with the hold, once a sync holds again, when the
#   person is forgotten, and when the Org Graph records them leaving by any
#   path ({OrgGraph::SyncHandlers::UnwrittenLeavingClear}).
# - +return_held+: the HRIS reports a person back at work on a date before
#   the leaving the Org Graph holds, so the sync keeps them left
#   ({OrgGraph::PersonAggregate#return_held_from}). It names the person by
#   id, the return the sync would write and that leaving, one row per
#   person. It stands until a sync that returns the person no longer holds
#   their return, through syncs that stop returning them, and goes when they
#   are forgotten or the HRIS is disconnected.
# Nothing projects these rows.
#
class HrisSyncIssue < ApplicationRecord
  acts_as_tenant :tenant

  belongs_to :tenant
  belongs_to :notice_event, class_name: "Noticed::Event", optional: true

  # How long a sent notice's own hand-over has before a later sighting takes
  # it over; the sender's runs as soon as it commits.
  HAND_OVER_GRACE = 1.minute

  KINDS = %w[in_structure leavings_held login_address no_admin one_admin unrecorded_person refused_field leaving_date_held leaving_unwritten return_held].freeze

  # What a leavings_held issue counts. Of the people held, it keeps only these
  # and a digest no reader returns ({#held_people_digest}).
  HELD_COUNTS = %w[would_leave missing inactive employed].freeze

  # The facts a refused_field setting may name, as {Hris::StoredFieldCheck::Stored#setting} spells them.
  REFUSED_FACTS = { "fact:cost_centre" => "Cost centre", "fact:country" => "Site's country" }.freeze

  # An issue with the units it names, loaded for display.
  Row = Data.define(:issue, :unit, :parent, :structure_unit)

  # A login_address issue with the person it names.
  LoginRow = Data.define(:issue, :person)

  # A refused_field issue with what its setting is called.
  RefusedRow = Data.define(:issue, :setting_name)

  # A leaving_date_held issue with the person it names.
  HeldLeavingRow = Data.define(:issue, :person)

  # A return_held issue with the person it names.
  HeldReturnRow = Data.define(:issue, :person)

  # A leaving_unwritten issue with the person it names.
  UnwrittenLeavingRow = Data.define(:issue, :person)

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
  validates :person_id, :hris_left_on, :held_left_on, presence: true, if: -> { kind == "leaving_date_held" }
  validates :person_id, presence: true, if: -> { kind == "leaving_unwritten" }
  validates :person_id, :hris_returned_on, :held_left_on, presence: true, if: -> { kind == "return_held" }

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
  # longer stands. The row clears when a second admin appears or no other
  # member is left, so the admin is sent one notice each time it becomes true
  # ({.send_notice}). A send that fails before it is marked is sent again by
  # the next check.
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
        if issue.user_id == sole.user_id
          issue.update!(last_seen_on: today) unless issue.previously_new_record?
        else
          issue.update!(user_id: sole.user_id, first_seen_on: today, last_seen_on: today, notified_at: nil, notice_event: nil)
        end
        send_notice(issue)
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

  # Sends an issue's notice once, after the caller commits: in its own
  # transaction, under the row's lock, unless the row is gone, names another
  # login or has told it already ({#told?}). The notice, its mark and
  # +notice_event_id+ commit together, so a raise before then leaves the
  # notice for the next sighting to send. Its delivery job is queued only
  # after that commits, and +notice_event_id+ clears once the queue takes it.
  # A sighting that finds the row told with +notice_event_id+ still set, a
  # {HAND_OVER_GRACE} after the send, queues that job instead ({#late_notice}).
  # It moves +notified_at+ on under the lock, so the next sighting gives this
  # hand-over its own grace, and leaves +updated_at+ alone, as a sync reads it
  # to tell a changed hold. A stop after the queue took the job but before the
  # clear queues it twice. A row that clears, or moves to another admin, before
  # the queue takes the job drops it: the notice stays in the inbox it reached,
  # and no Slack goes out for a hold that is gone or to a reader no longer its
  # admin.
  #
  # @param issue [HrisSyncIssue] a leavings_held or one_admin issue
  # @return [void]
  def self.send_notice(issue)
    return if issue.told? && issue.notice_event_id.nil?

    id, user_id, tenant_id = issue.id, issue.user_id, issue.tenant_id
    ActiveRecord.after_all_transactions_commit do
      ActsAsTenant.without_tenant do
        transaction do
          OrgGraph::Forgetting.hold_off_erasure(tenant_id)
          held = lock.find_by(id:, user_id:)
          next unless held

          if held.told?
            next unless held.notified_at.before?(HAND_OVER_GRACE.ago)

            event = held.late_notice
            held.update_columns(notified_at: Time.current) if event
          else
            event = held.deliver_notice
            held.update!(notified_at: Time.current, notified_user_id: user_id, notice_event: event)
          end
          ActiveRecord.after_all_transactions_commit { hand_over(id, event) } if event
        end
      end
    rescue => e
      Rails.error.report(e, handled: true, context: { tenant_id: })
    end
  end
  private_class_method :send_notice

  # Queues a notice's delivery job, then clears the row's mark that it waits,
  # unless another notice has taken its place since. Runs after the row's lock
  # is released, as the jobs' database is not this one.
  def self.hand_over(id, event)
    Noticed::EventJob.perform_later(event) { |job| raise job.enqueue_error if job.enqueue_error }
    unscoped.where(id:, notice_event_id: event.id).update_all(notice_event_id: nil) if id
  end
  private_class_method :hand_over

  # Whether this row's notice went to the login it names now. A mark with no
  # login is a hold's, or one a release from before +notified_user_id+ made,
  # and reads as told. A mark for another login reads as unsent: a release
  # from before +notified_at+ moves the row to another admin without clearing
  # the mark.
  #
  # @return [Boolean]
  def told? = notified_at.present? && (notified_user_id.nil? || notified_user_id == user_id)

  # The notice a late hand-over queues: the one still waiting, and nil when
  # the queue already took it, as two sightings past the grace each pass the
  # unlocked check and the second must not tell anyone again. A hold's is
  # brought up to the hold as it stands and its admins now, so the inbox and
  # Slack say the same of it and an admin removed since hears nothing more. A
  # one_admin notice names one login and nothing that changes, so it goes as
  # it was built.
  #
  # @return [Noticed::Event, nil]
  def late_notice
    return unless (event = notice_event)
    return event unless kind == "leavings_held"

    HrisLeavingsHeldNotifier.refresh_for(event, self)
  end

  # @return [Noticed::Event, nil] the notice, saved without its delivery job, even when it reaches no one; nil only when a one_admin row's login is gone
  def deliver_notice
    case kind
    when "leavings_held" then HrisLeavingsHeldNotifier.notify(self, enqueue_job: false)
    when "one_admin"
      user = User.find_by(id: user_id) if user_id
      SoleAdminNotifier.with(tenant_id:).deliver(user, enqueue_job: false) if user
    end
  end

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
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.leavings_held = find_by(tenant: Tenant.current!, kind: "leavings_held")

  # Records, or sees again, a sync the absence brake held, by counts alone.
  #
  # @param provider [String]
  # @param would_leave [Integer] the employed people the sync would have left
  # @param missing [Integer] of those, the ones the response no longer held
  # @param inactive [Integer] of those, the ones it marked inactive
  # @param employed [Integer] the employed people the brake weighed them against
  # @param people_digest [String, nil] {HrisLeavingsConfirmation.people_digest} of the people counted; nil for an empty response
  # @param returned_nobody [Boolean] whether the response held nobody, which no confirmation lets through
  # @param today [Date, nil] the tenant's today when nil
  # @param syncing_as [Tenant, nil] the tenant as the sync read it when it began;
  #   when given, nothing is recorded once the sync was turned off or another
  #   account saved since
  # @return [HrisSyncIssue, nil] nil when nothing was recorded
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.record_leavings_held(provider:, would_leave:, missing:, inactive:, employed:, people_digest: nil, returned_nobody: false,
                                today: nil, syncing_as: nil)
    tenant = Tenant.current!
    today ||= tenant.today
    counts = { "would_leave" => would_leave, "missing" => missing, "inactive" => inactive, "employed" => employed,
               "people_digest" => people_digest, "returned_nobody" => (true if returned_nobody) }.compact
    transaction do
      next unless still_syncing_as?(syncing_as)

      issue = create_or_find_by!(kind: "leavings_held") do
        it.assign_attributes(provider:, counts:, first_seen_on: today, last_seen_on: today)
      end
      # Touched even when nothing changed, so a run that read the hold before can tell it was recorded since.
      issue.lock!.update!(provider:, counts:, last_seen_on: today, updated_at: Time.current) unless issue.previously_new_record?
      # They were of the last sync that let leavings through, and this one held them.
      where(tenant:, kind: "leaving_unwritten").delete_all
      send_notice(issue)
      void_unanswering_confirmation(issue)
      issue
    end
  end

  # A pending confirmation of the hold as it read before can't be shown, so
  # no sync may apply it either.
  def self.void_unanswering_confirmation(issue)
    pending = HrisLeavingsConfirmation.pending_one
    return if pending.nil? || pending.answers_hold?(issue)

    HrisLeavingsConfirmation.void_pending!(counts: HrisLeavingsConfirmation.held_counts(issue.counts))
  end
  private_class_method :void_unanswering_confirmation

  # Clears the current tenant's leavings_held issue, once nothing is held: a
  # sync that writes its leavings, or the HRIS disconnected. A confirmation
  # still pending answered a hold that is gone, so it is settled with it.
  #
  # @param as_seen [Array<Array(String, Time)>, nil] a {.leavings_held_seen}
  #   read; when given, the hold clears only if it still reads so, and a hold
  #   recorded or changed since is kept; one that read no hold settles nothing
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.clear_leavings_held(as_seen: nil)
    tenant = Tenant.current!
    transaction do
      # The hold before the confirmation, as a confirming admin takes them.
      held = where(tenant:, kind: "leavings_held").lock
      held.load
      next if as_seen && held.map { [ it.id, it.updated_at ] } != as_seen
      # A pending confirmation then answers a hold another sync recorded since.
      next if as_seen && held.empty?

      HrisLeavingsConfirmation.void_pending!
      # By id, as a hold another sync recorded after the read above is one this clear never saw.
      where(id: held.map(&:id)).delete_all
      where(tenant:, kind: "leaving_unwritten").delete_all
    end
  end

  # The current tenant's hold as it reads now, for {.clear_leavings_held}'s as_seen.
  #
  # @return [Array<Array(String, Time)>]
  def self.leavings_held_seen = where(tenant: Tenant.current!, kind: "leavings_held").order(:id).pluck(:id, :updated_at)

  # The digest of the people a leavings_held issue counted. Read it only
  # here: it never leaves the server, so no reader of the counts returns it.
  #
  # @return [String, nil]
  def held_people_digest = counts["people_digest"]

  # The token a confirmation must carry back: a keyed hash of this tenant,
  # this hold and the people it counted. It names no one and can't be turned
  # back into ids. A sync that records the same people keeps it; a changed set
  # of people, another hold or another tenant gives another.
  #
  # @return [String, nil] nil for a hold recorded with no people digest
  def held_version
    digest = held_people_digest.presence or return
    key = Rails.application.key_generator.generate_key("hris-leavings-held-version")
    OpenSSL::HMAC.hexdigest("SHA256", key, [ tenant_id, id, digest ].join("\0"))
  end

  # @return [Boolean] whether a leavings_held issue came from a response that held nobody
  def returned_nobody? = counts["returned_nobody"] == true

  # The confirmation a sync let through on a leavings_held issue and couldn't
  # write in full. Its counts still count the people it wrote, so it stands
  # until the next sync records the issue again.
  #
  # @return [String, nil] the confirmation's id
  def shortfall_of = counts["shortfall_of"]

  # Marks a leavings_held issue as the one a confirmation fell short on.
  # Recording the issue again replaces its counts, which clears the mark.
  #
  # @param confirmation_id [String]
  # @return [void]
  def stand_shortfall!(confirmation_id) = update!(counts: counts.merge("shortfall_of" => confirmation_id))

  # Whether an admin could let a leavings_held issue through. A response
  # that held nobody can't be, nor a hold recorded with no people digest,
  # as no confirmation could be checked against the people it held, nor
  # one whose shortfall stands.
  #
  # @return [Boolean]
  def confirmable? = !returned_nobody? && held_people_digest.present? && shortfall_of.nil?

  # What a leavings_held issue tells an admin: what the brake held, who keeps
  # access while it holds, and what to do. A confirmed sync between its first
  # and last day may have marked people as left, so it never says none were.
  #
  # @return [String]
  def leavings_held_message
    access = if shortfall_of
      "A sync let them through and couldn't write all of them. Anyone it didn't mark as left keeps their access " \
        "until a sync lets the rest through."
    else
      "Anyone who has really left keeps their access until a sync lets the leavings through."
    end
    [ "Since #{first_seen_on.strftime('%-d %b %Y')}, HRIS syncs have held back leavings: #{held_counts_sentence}", access,
      "Last held on #{last_seen_on.strftime('%-d %b %Y')}.", leavings_held_remedy ].compact.join(" ")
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

  # The leaving_date_held issues naming someone not forgotten.
  #
  # @return [Array<HeldLeavingRow>] oldest first
  def self.held_leaving_rows
    issues = where(kind: "leaving_date_held")
      .joins("JOIN people ON people.id = hris_sync_issues.person_id AND people.forgotten_at IS NULL")
      .order(:first_seen_on, :person_id).to_a
    people = Person.where(id: issues.map(&:person_id)).index_by(&:id)
    issues.map { HeldLeavingRow.new(issue: it, person: people[it.person_id]) }
  end

  # The return_held issues naming someone not forgotten.
  #
  # @return [Array<HeldReturnRow>] oldest first
  def self.held_return_rows
    issues = where(kind: "return_held")
      .joins("JOIN people ON people.id = hris_sync_issues.person_id AND people.forgotten_at IS NULL")
      .order(:first_seen_on, :person_id).to_a
    people = Person.where(id: issues.map(&:person_id)).index_by(&:id)
    issues.map { HeldReturnRow.new(issue: it, person: people[it.person_id]) }
  end

  # The leaving_unwritten issues naming someone not forgotten.
  #
  # @return [Array<UnwrittenLeavingRow>] oldest first
  def self.unwritten_leaving_rows
    issues = where(kind: "leaving_unwritten")
      .joins("JOIN people ON people.id = hris_sync_issues.person_id AND people.forgotten_at IS NULL")
      .order(:first_seen_on, :person_id).to_a
    people = Person.where(id: issues.map(&:person_id)).index_by(&:id)
    issues.map { UnwrittenLeavingRow.new(issue: it, person: people[it.person_id]) }
  end

  # Records the people whose leaving a sync let through and couldn't write,
  # in place of those the last such sync recorded. A person seen again keeps
  # the day they were first seen. Nothing is recorded once the hold reads
  # otherwise than +as_seen+, or when there is none: the notice they sit
  # beside is gone, or a later sync speaks for it.
  #
  # @param provider [String]
  # @param person_ids [Enumerable<String>] the people whose leaving wasn't written
  # @param as_seen [Array<Array(String, Time)>] a {.leavings_held_seen} read
  #   from when the sync decided to let the leavings through
  # @param today [Date]
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.record_leavings_unwritten(provider:, person_ids:, as_seen:, today: ActsAsTenant.current_tenant.today)
    tenant = Tenant.current!
    transaction do
      held = where(tenant:, kind: "leavings_held").lock.to_a
      next if held.empty? || held.map { [ it.id, it.updated_at ] } != as_seen

      where(tenant:, kind: "leaving_unwritten").where.not(person_id: person_ids.to_a).delete_all
      person_ids.each do |person_id|
        issue = find_or_initialize_by(kind: "leaving_unwritten", person_id:)
        issue.first_seen_on ||= today
        issue.update!(provider:, last_seen_on: today)
      end
    end
  end

  # @param person_id [String] a person being forgotten, or one a sync recorded
  #   whose leaving committed while it did
  # @return [void]
  def self.clear_leaving_unwritten(person_id) = where(kind: "leaving_unwritten", person_id:).delete_all

  # Records, or sees again, a person whose leaving a sync held to their latest
  # return. A new date from the HRIS keeps the day it was first seen.
  #
  # @param person_id [String]
  # @param provider [String]
  # @param hris_left_on [Date] the leaving date the HRIS sent
  # @param held_left_on [Date] the later leaving date the Org Graph holds
  # @param today [Date]
  # @param syncing_as [Tenant, nil] the tenant as the sync read it when it
  #   began; when given, nothing is recorded once another account was saved or
  #   the HRIS disconnected since. Turning the sync off clears no leaving date,
  #   so it stops none either.
  # @return [void]
  def self.record_leaving_date_held(person_id:, provider:, hris_left_on:, held_left_on:, today: ActsAsTenant.current_tenant.today,
                                    syncing_as: nil)
    transaction do
      next unless still_syncing_as?(syncing_as, :hris_account_as?)

      issue = find_or_initialize_by(kind: "leaving_date_held", person_id:)
      issue.first_seen_on ||= today
      issue.update!(provider:, hris_left_on:, held_left_on:, last_seen_on: today)
    end
  end

  # @param person_id [String] a person whose leaving the HRIS and the Org
  #   Graph now agree on, or who is being forgotten
  # @param syncing_as [Tenant, nil] as for {.record_leaving_date_held}: when
  #   given, a row another account's sync recorded is never cleared
  # @return [void]
  def self.clear_leaving_date_held(person_id, syncing_as: nil)
    transaction do
      next unless still_syncing_as?(syncing_as, :hris_account_as?)

      where(kind: "leaving_date_held", person_id:).delete_all
    end
  end

  # Records, or sees again, a person whose return a sync held, as the HRIS
  # dates it before their leaving. New dates keep the day it was first seen.
  #
  # @param person_id [String]
  # @param provider [String]
  # @param hris_returned_on [Date] the return the sync would write: the HRIS start date, or the sync's day
  # @param held_left_on [Date] the leaving the Org Graph holds, which it falls before
  # @param today [Date]
  # @param syncing_as [Tenant, nil] as for {.record_leaving_date_held}
  # @return [void]
  def self.record_return_held(person_id:, provider:, hris_returned_on:, held_left_on:, today: ActsAsTenant.current_tenant.today,
                              syncing_as: nil)
    transaction do
      next unless still_syncing_as?(syncing_as, :hris_account_as?)

      issue = find_or_initialize_by(kind: "return_held", person_id:)
      issue.first_seen_on ||= today
      issue.update!(provider:, hris_returned_on:, held_left_on:, last_seen_on: today)
    end
  end

  # @param person_id [String] a person whose return the sync no longer holds,
  #   or who is being forgotten
  # @param syncing_as [Tenant, nil] as for {.clear_leaving_date_held}
  # @return [void]
  def self.clear_return_held(person_id, syncing_as: nil)
    transaction do
      next unless still_syncing_as?(syncing_as, :hris_account_as?)

      where(kind: "return_held", person_id:).delete_all
    end
  end

  # Whether a row the sync read under +began+ may still be written. Each kind
  # asks the question whose answer changing clears it: the hold goes when the
  # switch flips or the account changes (+:hris_syncs_as?+), a leaving date
  # only with the account (+:hris_account_as?+). It takes the tenant row as
  # saving or disconnecting the HRIS does, so a save in flight commits,
  # clearing what it clears, before the write goes on.
  def self.still_syncing_as?(began, still = :hris_syncs_as?)
    return true unless began

    Tenant.where(id: Tenant.current!.id).lock("FOR KEY SHARE").first.public_send(still, began)
  end
  private_class_method :still_syncing_as?

  # Clears the issues that speak for the HRIS connected until now: the hold
  # on its leavings, and each leaving or return date it sent.
  #
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.clear_held_by_hris
    transaction do
      clear_leavings_held
      where(tenant: Tenant.current!, kind: %w[leaving_date_held return_held]).delete_all
    end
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

  # The counts a leavings_held issue held, as a sentence.
  #
  # @return [String]
  def held_counts_sentence
    would_leave, missing, inactive, employed = counts.values_at(*HELD_COUNTS)
    provider_label = HrisConfig.provider_label(provider)
    return "#{provider_label} returned none of the #{employed} employed people." if returned_nobody?

    "#{would_leave} of #{employed} employed people would have left at once (#{missing} missing from #{provider_label}, " \
      "#{inactive} marked inactive), more than the sync lets go in one run."
  end

  # What an admin can do about a leavings_held issue, or why they can't let it
  # through. Nothing once an admin has confirmed it and the sync is on.
  #
  # @return [String, nil]
  def leavings_held_remedy
    if returned_nobody?
      "Check the HRIS connection; leavings from an empty response can't be let through."
    elsif shortfall_of
      "The next sync weighs the rest again, and they can be confirmed then."
    elsif confirmable? && sync_refused?
      "The HRIS sync is off, so nobody can let these leavings through yet. The HRIS page says why, and how to turn " \
        "it back on#{'; then an admin can let them through once from there' unless confirmation_pending?}."
    elsif confirmable?
      "If this is a real change, an admin can let these leavings through once from the HRIS page." unless confirmation_pending?
    else
      "This hold was recorded before it could be confirmed. The next sync records it again, and it can be confirmed then."
    end
  end

  # Whether an admin has confirmed this hold and no sync has settled it yet,
  # by the test the HRIS page reads ({HrisLeavingsConfirmation#stands_for?}).
  #
  # @return [Boolean]
  def confirmation_pending? = HrisLeavingsConfirmation.pending.find_by(tenant_id:)&.stands_for?(self) || false

  # Confirming starts a sync, which a refused sync would turn away.
  #
  # @return [Boolean]
  def sync_refused?
    tenant.hris_config.configured?(tenant) && Hris::SyncRefused.for(tenant).present?
  end
end
