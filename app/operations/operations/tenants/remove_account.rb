# frozen_string_literal: true

# Removes an account with no person from the tenant, by an admin's hand
# ([#1031](https://github.com/espaliahq/espalia/issues/1031)). Its role and
# grants are recorded removed, naming the admin, and the account ends: it
# can't sign in here, its MCP access here ends and its notifications go. A
# login that belongs to another tenant, or a global admin, keeps its address
# and password; any other login is cleared.
#
# Approval is :in_app, as it takes someone's access away.
class Operations::Tenants::RemoveAccount < Operations::Base
  include Operations::PersonlessAccounts

  description "Remove an account with no person (account_id) from the active tenant, so it can no longer sign " \
              "in here. Its role and grants end, and its MCP access and notifications here go. Use it for an " \
              "account the tenant refuses since the person it stood for left, or one that should never have " \
              "joined. An account with a person ends when that person leaves or is forgotten, so it can't be " \
              "removed here. Refused unless the caller is a tenant admin, and refused when it would leave the " \
              "tenant with no admin. Returns the account removed."
  category :write
  approval :in_app

  parameter :account_id, String, required: true, allow_blank: false

  # @raise [Pundit::NotAuthorizedError] unless the caller is a tenant admin
  def policy_check
    authorize TenantUser, :destroy?
  end

  # @return [Hash] `{ account_id }`
  # @raise [ParameterError] for an account that isn't here, has a person or has ended, or removing the last admin
  def perform
    account = personless_account!
    PersonlessMemberships.new(ActsAsTenant.current_tenant).remove!(account, removed_by_id: context.person&.id)
    { account_id: account.id }
  rescue AccountGrants::Aggregate::AccountGone
    raise ParameterError, "account_id: that account has ended, or has a person"
  rescue AccountGrants::Aggregate::LastAdmin
    raise ParameterError, "account_id: that is the last tenant administrator, so promote another member first"
  end
end
