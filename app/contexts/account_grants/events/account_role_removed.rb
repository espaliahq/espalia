# frozen_string_literal: true

# An account that held a role was destroyed or forgotten, so it holds none.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :tenant_user_id the account
#   @option data [String, nil] :person_id the account's person
#   @option data [String] :effective_on ISO 8601 date it took effect
#   @option data [String, nil] :removed_by_id person_id of the actor, nil when none
#   @option data [String, nil] :removed_by_user_id user_id of an actor with no person here; absent otherwise
#   @option data [Boolean] :as_platform_admin true when that actor had no membership here; absent otherwise
#   @option data [String, nil] :acting_account_id the membership that actor acted through, when they had one; absent otherwise
#
class AccountGrants::Events::AccountRoleRemoved < RubyEventStore::Event
end
