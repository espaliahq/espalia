# frozen_string_literal: true

ForgottenPersonAudit.walk("integrations_hris_sync_issues") do
  create(:hris_leavings_confirmation, confirmed_by_user_id: User.find_by!(email: ForgottenPersonAuditTest::ERASED_EMAIL).id,
                                      outcome: "voided", settled_at: Time.current)
  {}
end
