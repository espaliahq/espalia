# frozen_string_literal: true

ForgottenPersonAudit.walk("integrations_hris_sync_issues") do
  @tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
  create(:hris_leavings_confirmation, confirmed_by_user_id: User.find_by!(email: ForgottenPersonAuditTest::ERASED_EMAIL).id,
                                      outcome: "voided", settled_at: Time.current)
  [ @quinn, @alex ].each do |person|
    HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                           held_left_on: Date.new(2026, 11, 1))
  end
  [ @quinn, @alex ].each do |person|
    HrisSyncIssue.record_return_held(person_id: person.id, provider: "hibob", hris_returned_on: Date.new(2026, 11, 5),
                                     held_left_on: Date.new(2026, 11, 20))
  end
  HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
  HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ @quinn.id, @alex.id ], as_seen: HrisSyncIssue.leavings_held_seen)
  {}
end
