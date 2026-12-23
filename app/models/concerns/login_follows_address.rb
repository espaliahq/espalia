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
# A login with no person doesn't outlive the address that tied it to
# someone: when the address changes, admitted or not, each membership in the
# tenant with no person whose login carries the old one ends
# ({PersonlessMemberships#end!}), as forgetting ends them.
#
# Locks the person, then the logins in id order, then writes their
# addresses, and only then takes grants locks, one tenant at a time in tenant
# id order ({PersonlessMemberships::Endings}), so no link lands on a
# membership as it ends. That pass covers this tenant's left-behind
# memberships and, in other tenants, those a moved login's old address kept
# refused. Provisioning and forgetting take them in the same order, and
# nothing that holds a grants lock writes an address another transaction
# could be writing too.
module LoginFollowsAddress
  extend ActiveSupport::Concern

  included do
    before_save { @logins_locked_on_save = nil }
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
      left_behind_ids = left_behind(from).pluck(:user_id)
      reached_ids = logins_reached_on_save
      logins = locked_logins(own_ids + left_behind_ids + reached_ids + holder_candidate_ids(except: own_ids))
      @logins_locked_on_save = logins.map(&:id)
      refuse_left_behind_since(from, logins)
      strays = logins.select { left_behind_ids.include?(it.id) }
      logins -= logins.select { (left_behind_ids + reached_ids).include?(it.id) && own_ids.exclude?(it.id) }
      own, holders = logins.partition { own_ids.include?(it.id) }
      there, elsewhere = own.partition { it.email == email }
      endings = PersonlessMemberships::Endings.new
      moved = elsewhere.select { move_login(it, from:, endings:) }
      left = elsewhere - moved
      clear_issues(there:, moved:)
      left.each { record(it, person_id: id) }
      settled_here = moved.map(&:id) + left.select { shut_out(it) }.map(&:id) + close_holders(holders)
      endings.add(tenant) { it.end!(from, strays) } if left_behind_ids.any?
      endings.run!
      settled_here
    end
    (@settled_login_ids ||= []).concat(settled)
  end

  def locked_logins(ids)
    User.lock(User::CREDENTIALS_LOCK).where(id: ids.uniq).order(:id).to_a
  end

  def left_behind(from)
    return TenantUser.none if from.blank? || from.casecmp?(email)

    PersonlessMemberships.new(tenant).carrying(from)
  end

  # Any other logins this save goes on to lock, taken here so every login
  # lock of the save is one batch in id order.
  def logins_reached_on_save = []

  # One that commits after this read is the same as someone signing up at
  # the old address a moment after the change, which the design allows.
  def refuse_left_behind_since(from, locked)
    appeared = TenantUser.uncached { left_behind(from).pluck(:user_id) } - locked.map(&:id)
    raise PersonlessMemberships::LoginAppeared if appeared.any?
  end

  def linked_here_to_others
    TenantUser.where(tenant_id:).where.not(person_id: [ id, nil ])
  end

  def holder_candidate_ids(except:)
    User.where(email:).where.not(id: except).where(id: linked_here_to_others.select(:user_id)).pluck(:id)
  end

  def move_login(login, from:, endings:)
    return false unless login.email == from && !linked_person_holds?(login, other_than: email)

    User.transaction(requires_new: true) { login.replace_credentials!(email:, endings:) }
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
