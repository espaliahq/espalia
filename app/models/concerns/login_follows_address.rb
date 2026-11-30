# frozen_string_literal: true

# Keeps each login's address its own person's, so a reset link or a Google
# sign-in by that address reaches that person. When a person's address
# changes, each login linked to them moves to the new address with fresh
# credentials ({User#replace_credentials!}): a change of address can be a
# correction, and whatever the old address opened must not carry over.
#
# A login it can't move keeps its address, and sign-in by address refuses it
# until it is settled ({User#address_disputed?}). Such a login is recorded as
# an {HrisSyncIssue} for admins, by id only, and never loses a membership or
# a role here. When a person takes an address a login linked here to another
# person holds, that login's credentials are replaced too, and it is recorded.
#
# Locks the person, then the logins in id order, the order provisioning and
# forgetting take them.
module LoginFollowsAddress
  extend ActiveSupport::Concern

  included do
    before_update :hold_stored_address, if: :will_save_change_to_email?
    after_save :settle_logins_for_address, if: -> { saved_change_to_email? && email.present? }
    after_commit :close_settled_logins_connections
    after_rollback { @settled_login_ids = nil }
  end

  private

  def hold_stored_address
    stored = self.class.unscoped.lock.where(id:).pick(:email)
    return if stored == email_in_database

    errors.add(:email, :changed_meanwhile)
    throw :abort
  end

  def settle_logins_for_address
    from = email_before_last_save
    @settled_login_ids = ActsAsTenant.without_tenant do
      own = locked_logins(TenantUser.where(person_id: id).select(:user_id))
      there, elsewhere = own.partition { it.email == email }
      moved = elsewhere.select { move_login(it, from:) }
      HrisSyncIssue.unscoped.where(kind: "login_address", user_id: (there + moved).map(&:id)).delete_all
      (elsewhere - moved).each { record(it, person_id: id) }
      moved.map(&:id) + close_logins_holding_address(except: own)
    end
  end

  def locked_logins(ids)
    User.lock(User::CREDENTIALS_LOCK).where(id: ids).order(:id).to_a
  end

  def move_login(login, from:)
    return false unless login.email == from && others_linked_agree?(login)

    User.transaction(requires_new: true) { login.replace_credentials!(email:) }
    true
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    false
  end

  def others_linked_agree?(login)
    TenantUser.where(user_id: login.id).where.not(person_id: id).joins(:person)
      .where(people: { forgotten_at: nil }).where.not(people: { email: }).none?
  end

  def close_logins_holding_address(except:)
    linked_here = TenantUser.where(tenant_id:).where.not(person_id: [ id, nil ])
    holders = locked_logins(User.where(email:).where.not(id: except.map(&:id)).select(:id)).select do |login|
      linked_here.exists?(user_id: login.id)
    end
    holders.each do |login|
      login.replace_credentials!
      record(login, person_id: linked_here.find_by(user_id: login.id).person_id)
    end
    holders.map(&:id)
  end

  def record(login, person_id:)
    ActsAsTenant.with_tenant(tenant) do
      HrisSyncIssue.record_login_address(user_id: login.id, person_id:, provider: hris_source.presence || "manual")
    end
  end

  def close_settled_logins_connections
    ids, @settled_login_ids = @settled_login_ids, nil
    ApplicationCable::Connection.disconnect(ids) if ids.present?
  end
end
