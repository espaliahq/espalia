# frozen_string_literal: true

# Finds the account with no person an operation names by its own id, its
# typeid or its uuid. An account with a person is named by its person, so
# the two can't disagree.
module Operations::PersonlessAccounts
  private

  # @return [TenantUser]
  # @raise [Operations::Base::ParameterError] when no account with no person has that id here
  def personless_account!
    account_id = params[:account_id].to_s
    account = if account_id.start_with?("#{TenantUser.typeid_prefix}_")
      TenantUser.find_by_typeid(account_id)
    else
      TenantUser.find_by(id: account_id.downcase)
    end
    raise Operations::Base::ParameterError, "account_id: no account with no person has that id here" if account.nil? || account.person_id

    account
  end
end
