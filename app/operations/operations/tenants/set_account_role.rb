# frozen_string_literal: true

# Makes a person's account a member or an admin of the tenant ([#540](https://github.com/espaliahq/espalia/issues/540)).
# The organisation always keeps an admin, so demoting the last one is refused.
#
# Approval is :in_app, as it changes someone's permissions.
class Operations::Tenants::SetAccountRole < Operations::Base
  include Operations::PersonAccounts
  include Operations::PersonlessAccounts

  # Raised when promoting an account whose tie names someone forgotten or no longer admitted.
  class AccountRefused < ParameterError; end

  description "Set the role of an account in the active tenant: member, or admin. Name the account by its " \
              "person (person_id) or, for an account with no person yet, by its own id (account_id); give one. " \
              "An admin manages the tenant's people, settings and permissions. Refused unless the caller is a " \
              "tenant admin, and refused when it would leave the tenant with no admin. An account tied to someone " \
              "who has left may only be made a member. Returns the account, its " \
              "person and their role."
  category :write
  approval :in_app

  parameter :person_id, String, allow_blank: false
  parameter :account_id, String, allow_blank: false
  parameter :role, String, required: true, allow_blank: false
  requires_any_of :person_id, :account_id, message: "person_id: give a person_id, or an account_id for an account with no person"
  excludes :person_id, :account_id, message: "person_id: give a person_id or an account_id, not both"

  # @raise [Pundit::NotAuthorizedError] unless the caller is a tenant admin
  def policy_check
    authorize TenantUser, :update?
  end

  # @return [Hash] `{ account_id, person_id, role }`
  # @raise [ParameterError] for neither or both of person_id and account_id, a person with no account or more than
  #   one, an account that isn't here or has a person, an unknown role, or demoting the last admin
  # @raise [AccountRefused] when promoting an account tied to someone forgotten or no longer admitted
  def perform
    role = params[:role].to_s
    account = named_account(role)

    AccountGrants::CommandHandler.new.set_role(account, role, **acted_by(:set))
    { account_id: account.id, person_id: account.person_id, role: account.reload.role }
  rescue AccountGrants::Aggregate::LastAdmin
    raise ParameterError, "role: that is the last tenant administrator, so promote another member first"
  rescue AccountGrants::Aggregate::RoleRefused
    raise AccountRefused, "account_id: #{TenantUser::NO_ONE_HERE}"
  end

  private

  def check_params!
    return if AccountGrants::Aggregate::ROLES.include?(params[:role].to_s)

    raise ParameterError, "role: must be one of #{AccountGrants::Aggregate::ROLES.join(', ')}"
  end

  def named_account(role)
    return sole_account!("the role can't be changed") if params[:person_id]

    account = personless_account!
    raise AccountRefused, "account_id: #{TenantUser::NO_ONE_HERE}" if role != "member" && account.refused_for_tie?

    account
  end
end
