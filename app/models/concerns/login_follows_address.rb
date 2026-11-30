# frozen_string_literal: true

# Moves a person's logins to the person's new address when it changes, so a
# reset link or a Google sign-in by that address reaches this person. The
# move replaces the login's credentials ({User#replace_credentials!}): a
# change of address can be a correction, and whatever the old address opened
# must not carry over. A login it can't move keeps its address, and sign-in
# by address refuses it until it is settled ({User#address_disputed?}).
#
# Locks the person, then the logins in id order, the order provisioning and
# forgetting take them.
module LoginFollowsAddress
  extend ActiveSupport::Concern

  included do
    before_update :hold_stored_address, if: :will_save_change_to_email?
    after_update :move_logins_to_new_address, if: :saved_change_to_email?
    after_commit :close_moved_logins_connections
    after_rollback { @moved_login_ids = nil }
  end

  private

  def hold_stored_address
    stored = self.class.unscoped.lock.where(id:).pick(:email)
    return if stored == email_in_database

    errors.add(:email, :changed_meanwhile)
    throw :abort
  end

  def move_logins_to_new_address
    from, to = saved_change_to_email
    logins = ActsAsTenant.without_tenant do
      User.lock(User::CREDENTIALS_LOCK).where(id: TenantUser.where(person_id: id).select(:user_id)).order(:id).to_a
    end
    @moved_login_ids = logins.select { move_login(it, from:, to:) }.map(&:id)
  end

  def move_login(login, from:, to:)
    return false unless login.email == from && others_linked_agree?(login, to)

    User.transaction(requires_new: true) { login.replace_credentials!(email: to) }
    true
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    false
  end

  def others_linked_agree?(login, address)
    ActsAsTenant.without_tenant do
      TenantUser.where(user_id: login.id).where.not(person_id: id).joins(:person)
        .where(people: { forgotten_at: nil }).where.not(people: { email: address }).none?
    end
  end

  def close_moved_logins_connections
    ids, @moved_login_ids = @moved_login_ids, nil
    ApplicationCable::Connection.disconnect(ids) if ids.present?
  end
end
