# frozen_string_literal: true

FactoryBot.define do
  factory :hris_leavings_confirmation do
    tenant { ActsAsTenant.current_tenant }
    hold_id { SecureRandom.uuid_v7 }
    provider { "hibob" }
    counts { { "would_leave" => 7, "missing" => 7, "inactive" => 0, "employed" => 12 } }
    people_digest { "d" * 64 }
    connection_digest { tenant.hris_connection_digest }
    hold_first_seen_on { Date.new(2026, 12, 1) }
    confirmed_by_user_id { SecureRandom.uuid_v7 }
    confirmed_at { Time.zone.local(2026, 12, 2, 9) }
  end
end
