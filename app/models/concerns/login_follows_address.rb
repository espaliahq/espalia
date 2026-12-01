# frozen_string_literal: true

# Keeps each login's address its own person's, so a reset link or a Google
# sign-in by that address reaches that person. When a person's address
# changes, each login linked to them moves to the new address with fresh
# credentials ({User#replace_credentials!}): a change of address can be a
# correction, and whatever the old address opened must not carry over.
#
# A login it can't move keeps its address, and sign-in by address refuses it
# until it is settled ({User#address_disputed?}). Its credentials are
# replaced too, unless another person it is linked to still holds that
# address. Such a login is recorded as an {HrisSyncIssue} for admins, by id
# only, and never loses a membership or a role here. When a person takes an address a login linked here to another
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
    settled = ActsAsTenant.without_tenant do
      own_ids = TenantUser.where(person_id: id).pluck(:user_id)
      logins = locked_logins(own_ids + holder_candidate_ids(except: own_ids))
      own, holders = logins.partition { own_ids.include?(it.id) }
      there, elsewhere = own.partition { it.email == email }
      moved = elsewhere.select { move_login(it, from:) }
      left = elsewhere - moved
      clear_issues(there:, moved:)
      left.each { record(it, person_id: id) }
      moved.map(&:id) + left.select { shut_out(it) }.map(&:id) + close_holders(holders)
    end
    (@settled_login_ids ||= []).concat(settled)
  end

  def locked_logins(ids)
    User.lock(User::CREDENTIALS_LOCK).where(id: ids).order(:id).to_a
  end

  def linked_here_to_others
    TenantUser.where(tenant_id:).where.not(person_id: [ id, nil ])
  end

  def holder_candidate_ids(except:)
    User.where(email:).where.not(id: except).where(id: linked_here_to_others.select(:user_id)).pluck(:id)
  end

  def move_login(login, from:)
    return false unless login.email == from && !linked_person_holds?(login, other_than: email)

    User.transaction(requires_new: true) { login.replace_credentials!(email:) }
    true
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    login.reload
    false
  end

  def linked_person_holds?(login, other_than: nil)
    links = TenantUser.where(user_id: login.id).where.not(person_id: id).joins(:person).where(people: { forgotten_at: nil })
    return links.where("lower(people.email) IS DISTINCT FROM ?", other_than).exists? if other_than

    links.where("lower(people.email) = ?", login.email).exists?
  end

  def shut_out(login)
    return false if linked_person_holds?(login)

    login.replace_credentials!
    true
  end

  def clear_issues(there:, moved:)
    issues = HrisSyncIssue.unscoped.where(kind: "login_address")
    issues.where(tenant_id:, user_id: there.map(&:id)).delete_all
    issues.where(user_id: moved.map(&:id)).delete_all
  end

  def close_holders(holders)
    holders = holders.select { it.email == email && linked_here_to_others.exists?(user_id: it.id) }
    holders.each do |login|
      login.replace_credentials!
      record(login, person_id: linked_here_to_others.find_by(user_id: login.id).person_id)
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
