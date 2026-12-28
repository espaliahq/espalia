# frozen_string_literal: true

# What the last HRIS sync read and would not write, the HRIS page's Sync
# issues card ([#494](https://github.com/espaliahq/espalia/issues/494)), the
# stored fields it leaves out of what it asks for, its Fields the sync leaves
# out card, and the people whose sign-in waits to be settled, its Sign-ins to
# settle card, and the leaving dates a return held back, its Leaving dates
# held card, and the returns a later leaving held back, its Returns held card. Whether the sync is off is the page's notice above them all; here it also names
# the runbooks that turn it back on, for whoever operates the installation.
# People by id and name only, never an address.
class Operations::Integrations::HrisSyncIssues < Operations::Base
  description "List what the HRIS sync read and would not write, oldest first. Under issues, each is " \
              "in_structure: the HRIS places a unit under a parent inside a unit's own structure, whose " \
              "types aren't the HRIS's to use, so the sync left the unit where it was. Each issue names " \
              "the unit, the parent the HRIS gave it and the unit whose structure that is, by id and " \
              "name, with the days a sync first and last read it. An issue clears once a sync no longer " \
              "reads it. Also lists, under sign_ins, each person whose address changed, by a sync or by " \
              "hand, when their login couldn't change with it, by id and name, with the days it was " \
              "first and last seen. That login can't sign in by its address until an operator settles " \
              "it. Under refused_fields, each level, fact or structure level whose chosen HRIS field " \
              "isn't a work field of a list or text type, or isn't listed any more, so the sync leaves it " \
              "out of what it asks the HRIS for: the setting's name, the field's id and label (null once unlisted), never a " \
              "value, with the days a sync first and last found it. Under held_leavings, each person whose " \
              "leaving the HRIS dates before their latest return, or before the start that followed it while the " \
              "Org Graph's own leaving falls on or after that start, so the Org Graph " \
              "holds a later date, by id " \
              "and name, with the HRIS's date (hris_left_on), the Org Graph's (held_left_on) and the days a " \
              "sync first and last saw it. Their retention period counts from held_left_on. It clears once a " \
              "sync no longer holds the HRIS's date back, as when the two agree or the HRIS dates the leaving " \
              "before its own start but not before the latest return, or once the person is forgotten. Under held_returns, each person the HRIS " \
              "shows back from a date before the leaving the Org Graph holds, so the Org Graph keeps them left, " \
              "by id and name, with the return the sync would write (hris_returned_on: the HRIS start date, or " \
              "the sync's own day when the HRIS sends none or a later one), the Org Graph's leaving " \
              "(held_left_on) and the days a sync first and last saw it. No Espalia command settles it: a sync " \
              "writes the return and clears it once the return no longer comes before the leaving, as on the " \
              "leaving date unless the HRIS start date is earlier. It also clears when the HRIS reports the " \
              "person inactive, or once the person is forgotten. leavings_held is null unless the HRIS " \
              "sync is configured. When it is, leavings_held holds something while a hold is outstanding: " \
              "a sync held back every leaving, because the absence brake held or the HRIS returned nobody, " \
              "and no sync has cleared it since. A sync clears it when it has no leavings to hold back. One " \
              "that runs during an Org Graph rebuild can leave it in place. It holds the counts alone " \
              "(would_leave, missing, inactive, employed), with no one's name. It also holds first_seen_on, " \
              "the day a sync first held, last_seen_on, the last day a sync held, and a message for the " \
              "admin. hold_id names the hold, and held_version is an opaque token for the people it counts, " \
              "which names no one; integrations_confirm_hris_leavings takes both, and refuses a held_version " \
              "that no longer matches the hold. held_version is null when confirmable is false. " \
              "unwritten_leavings counts the people whose leaving a sync let through, as too few left " \
              "for the brake to hold or as an admin confirmed, and couldn't write, and names each by id and name, " \
              "with the days a sync first and last couldn't write it; the hold stands until a sync writes them, " \
              "and each clears once the Org Graph records that person as left, by a sync or otherwise. " \
              "confirmable is false when the HRIS returned nobody, when the hold was recorded before it " \
              "could be confirmed, or when a confirmed sync let it through and couldn't write all its " \
              "leavings. No admin can let such a hold through; in the last two cases the next sync " \
              "records it again, and it can be confirmed then. " \
              "confirmation is null until an admin lets this hold through as it now reads. Then it holds when, " \
              "and who, by id and name, until a sync settles it. last_leavings_confirmation is the latest one a " \
              "sync settled, with its outcome. applied gives the run and the counts it let through. " \
              "attempted gives the runs that began, and says some or all of the leavings may have been " \
              "written; a run that stopped because the confirmation was withdrawn can also give written, " \
              "the counts it recorded. When a run finished but could not write every leaving, it gives that run and the " \
              "counts it wrote instead. voided says nothing was let through, and void_reason why: hold_changed when the " \
              "hold changed or cleared first, below_brake when the next sync read too few leavings for the brake to " \
              "hold, so its ordinary rule decided them and counts gives the leavings it read, operator when an " \
              "operator voided it, or null when the reason wasn't recorded; leavings_held says whether the hold can be confirmed again and whether it has been. sync_refused is null unless the sync is off " \
              "for this organisation; then it holds why, and the runbooks that turn it back on, in order. " \
              "Admins only."
  category :read
  approval :none

  ATTEMPTED = "A sync began letting these leavings through and did not finish, " \
              "so some or all of them may have been written."
  FELL_SHORT = "A sync let these leavings through and could not write all of them. counts gives the ones it wrote; " \
               "the next sync weighs the rest again."
  VOIDED = {
    "hold_changed" => "The hold changed or cleared before a sync used this confirmation, so nothing was let through.",
    "operator" => "An operator voided this confirmation before a sync used it, so nothing was let through. " \
                  "If the hold still shows, leavings_held says whether it can be confirmed again and whether it has been.",
    nil => "This confirmation was voided before a sync used it, so nothing was let through. " \
           "If the hold still shows, leavings_held says whether it can be confirmed again and whether it has been."
  }.freeze

  # Names the rule that decides the leavings, never the confirmation. It promises no write and no cleared
  # hold, since the run voids before it writes; leavings_held says whether the hold still stands.
  #
  # @param would_leave [Integer] the leavings the sync read
  # @return [String]
  def self.below_brake_message(would_leave)
    return "The next sync found no one leaving, so this confirmation let nobody through." if would_leave.zero?

    "The next sync found #{would_leave} #{would_leave == 1 ? 'person' : 'people'} leaving, too few for the brake " \
      "to hold, so the sync's ordinary rule decides their leaving, not this confirmation, which let nobody " \
      "through. If the hold still shows, leavings_held says whether it still stands."
  end

  def policy_check
    authorize :integrations, :show?
  end

  # @return [Hash] the issues
  def perform
    {
      issues: HrisSyncIssue.rows.map { |row| issue_payload(row) },
      sign_ins: HrisSyncIssue.login_rows.map { |row| sign_in_payload(row) },
      refused_fields: HrisSyncIssue.refused_rows.map { |row| refused_field_payload(row) },
      held_leavings: HrisSyncIssue.held_leaving_rows.map { |row| held_leaving_payload(row) },
      held_returns: HrisSyncIssue.held_return_rows.map { |row| held_return_payload(row) },
      leavings_held:,
      last_leavings_confirmation:,
      sync_refused:
    }
  end

  private

  def sync_refused
    tenant = ActsAsTenant.current_tenant
    refusal = Hris::SyncRefused.for(tenant) if tenant.hris_config.configured?(tenant)
    { message: refusal.message, runbooks: refusal.runbooks } if refusal
  end

  # Nothing once the sync is off: no sync will let the leavings through, as the message says.
  def leavings_held
    tenant = ActsAsTenant.current_tenant
    return unless tenant.hris_config.configured?(tenant)

    issue = HrisSyncIssue.leavings_held or return

    { hold_id: issue.id }.merge(
      issue.counts.symbolize_keys.slice(*HrisSyncIssue::HELD_COUNTS.map(&:to_sym)),
      provider: issue.provider,
      first_seen_on: issue.first_seen_on.iso8601,
      last_seen_on: issue.last_seen_on.iso8601,
      message: issue.leavings_held_message,
      confirmable: issue.confirmable?,
      held_version: (issue.held_version if issue.confirmable?),
      unwritten_leavings: unwritten_leavings,
      confirmation: HrisLeavingsConfirmation.pending_for(issue)&.then { confirmation_payload(it) }
    )
  end

  def unwritten_leavings
    people = HrisSyncIssue.unwritten_leaving_rows.map do |row|
      { person_id: row.person.id, person_name: row.person.name,
        first_seen_on: row.issue.first_seen_on.iso8601, last_seen_on: row.issue.last_seen_on.iso8601 }
    end
    { count: people.size, people: }
  end

  def last_leavings_confirmation
    confirmation = HrisLeavingsConfirmation.last_settled or return

    confirmation_payload(confirmation).merge(outcome: confirmation.outcome,
                                             settled_at: confirmation.settled_at.utc.iso8601,
                                             **outcome_payload(confirmation))
  end

  def confirmation_payload(confirmation)
    { confirmed_at: confirmation.confirmed_at.utc.iso8601, confirmed_by: confirmation.confirmed_by }
  end

  def outcome_payload(confirmation)
    case confirmation.outcome
    when "applied"
      settled_run(confirmation)
    when "attempted"
      return settled_run(confirmation).merge(message: FELL_SHORT) if confirmation.fell_short?

      { runs: confirmation.attempts.map { attempt_payload(it) }, message: ATTEMPTED }
    else
      voided_payload(confirmation)
    end
  end

  def voided_payload(confirmation)
    return { void_reason: confirmation.void_reason, message: VOIDED.fetch(confirmation.void_reason, VOIDED[nil]) } unless confirmation.void_reason == "below_brake"

    counts = confirmation.settled_counts.to_h
    { void_reason: "below_brake", counts: counts.symbolize_keys, message: self.class.below_brake_message(counts["would_leave"].to_i) }
  end

  def attempt_payload(attempt)
    run = { run: attempt["correlation_id"], began_at: Time.zone.parse(attempt["at"]).utc.iso8601 }
    attempt["written"] ? run.merge(written: attempt["written"].symbolize_keys) : run
  end

  def settled_run(confirmation)
    { run: confirmation.settled_correlation_id, counts: confirmation.settled_counts.symbolize_keys }
  end

  def sign_in_payload(row)
    {
      person_id: row.person.id,
      person_name: row.person.name,
      first_seen_on: row.issue.first_seen_on.iso8601,
      last_seen_on: row.issue.last_seen_on.iso8601
    }
  end

  def held_leaving_payload(row)
    issue = row.issue
    {
      person_id: row.person.id,
      person_name: row.person.name,
      hris_left_on: issue.hris_left_on.iso8601,
      held_left_on: issue.held_left_on.iso8601,
      first_seen_on: issue.first_seen_on.iso8601,
      last_seen_on: issue.last_seen_on.iso8601
    }
  end

  def held_return_payload(row)
    issue = row.issue
    {
      person_id: row.person.id,
      person_name: row.person.name,
      hris_returned_on: issue.hris_returned_on.iso8601,
      held_left_on: issue.held_left_on.iso8601,
      first_seen_on: issue.first_seen_on.iso8601,
      last_seen_on: issue.last_seen_on.iso8601
    }
  end

  def refused_field_payload(row)
    issue = row.issue
    {
      setting: row.setting_name,
      field_id: issue.field_id,
      field_label: issue.field_label,
      first_seen_on: issue.first_seen_on.iso8601,
      last_seen_on: issue.last_seen_on.iso8601
    }
  end

  def issue_payload(row)
    issue = row.issue
    {
      kind: issue.kind,
      provider: issue.provider,
      unit_id: issue.unit_id,
      unit_name: row.unit&.name,
      parent_id: issue.parent_id,
      parent_name: row.parent&.name,
      structure_unit_id: issue.structure_unit_id,
      structure_unit_name: row.structure_unit&.name,
      first_seen_on: issue.first_seen_on.iso8601,
      last_seen_on: issue.last_seen_on.iso8601
    }
  end
end
