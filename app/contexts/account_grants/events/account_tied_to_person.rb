# frozen_string_literal: true

# An account with no person was tied to the person who held its login's
# address before the login moved off it, so that person's leaving ends it.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :tenant_user_id the account
#   @option data [String] :person_id the person it is tied to
#   @option data [String] :effective_on ISO 8601 date it took effect
#   @option data [String] :reason "address_moved"
#
class AccountGrants::Events::AccountTiedToPerson < RubyEventStore::Event
end
