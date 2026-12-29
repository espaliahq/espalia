# frozen_string_literal: true

# Links an account with no person to a person here, by an admin's hand
# ([#994](https://github.com/espaliahq/espalia/issues/994)). It brings back an
# account refused for the person it was tied to, without changing anyone's
# address. Its link follows every rule another link does, and names the admin
# who made it.
#
# Approval is :in_app, as it gives a login a person's access.
class Operations::Tenants::LinkAccount < Operations::Base
  include Operations::PersonlessAccounts

  REFUSALS = {
    AccountGrants::Aggregate::LinkTaken => "person_id: that person already has an account here",
    AccountGrants::Aggregate::PersonLeft => "person_id: that person has left the organisation",
    AccountGrants::Aggregate::PersonForgotten => "person_id: that person was forgotten",
    AccountGrants::Aggregate::PersonTiedElsewhere => "person_id: another account is tied to that person, so it can't be linked to this one",
    AccountGrants::Aggregate::MembershipEnded => "account_id: this account was tied to someone forgotten, so it can't be linked; remove it instead",
    AccountGrants::Aggregate::AccountGone => "account_id: that account has ended",
    AccountGrants::Aggregate::TieChanged => "account_id: the account changed while it was being linked; try again"
  }.freeze

  description "Link an account with no person yet (account_id) to a person in the active tenant (person_id), so " \
              "the account signs in as them. Use it for an account the tenant refuses since the person it stood " \
              "for left, or one that never found its person. The person must be here, not have left, have no " \
              "account, and have no other account tied to them. Refused unless the caller is a tenant admin. " \
              "Returns the account and its person."
  category :write
  approval :in_app

  parameter :account_id, String, required: true, allow_blank: false
  parameter :person_id, String, required: true, allow_blank: false

  # @raise [Pundit::NotAuthorizedError] unless the caller is a tenant admin
  def policy_check
    authorize TenantUser, :link?
  end

  # @return [Hash] `{ account_id, person_id }`
  # @raise [ParameterError] for an account that isn't here or has a person, a person who isn't here, or any link
  #   the rules refuse
  def perform
    account = personless_account!
    person = Person.find_by(id: params[:person_id].to_s.downcase)
    raise ParameterError, "person_id: no person has that id here" unless person

    account.link_to!(person, match: :admin, **acted_by(:linked))
    { account_id: account.id, person_id: person.id }
  rescue AccountGrants::Aggregate::TieChanged => e
    raise TemporaryError, REFUSALS.fetch(e.class)
  rescue *REFUSALS.keys => e
    raise ParameterError, REFUSALS.fetch(e.class)
  end
end
