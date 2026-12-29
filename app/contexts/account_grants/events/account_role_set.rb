# frozen_string_literal: true

# An account's role in the tenant was set: a member, or an admin.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :tenant_user_id the account
#   @option data [String, nil] :person_id the account's person
#   @option data [String] :role "member" or "admin"
#   @option data [String] :effective_on ISO 8601 date it took effect
#   @option data [String, nil] :set_by_id person_id of the actor, nil when none
#   @option data [String, nil] :set_by_user_id user_id of an actor with no person here; absent otherwise
#   @option data [Boolean] :as_platform_admin true when that actor had no membership here; absent otherwise
#   @option data [String, nil] :acting_account_id the membership that actor acted through, when they had one; absent otherwise
#   @option data [Boolean] :already_held true when recorded from a role held before roles were events
#
class AccountGrants::Events::AccountRoleSet < RubyEventStore::Event
end
