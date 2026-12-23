# frozen_string_literal: true

ForgottenPersonAudit.walk("integrations_hris_sync_issues") do
  create(:hris_leavings_confirmation, confirmed_by_user_id: User.find_by!(email: ForgottenPersonAuditTest::ERASED_EMAIL).id,
                                      outcome: "voided", settled_at: Time.current)
  [ @quinn, @alex ].each do |person|
    HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                           held_left_on: Date.new(2026, 11, 1))
  end
  {}
end
