# frozen_string_literal: true

# Represents a user's membership in a tenant.
#
# TenantUser is the join record between a global User (Devise identity) and a
# Tenant (organisation). It carries the user's role within that tenant and an
# optional link to the Person domain entity for that tenant.
#
# A user may have multiple TenantUser records (one per tenant they belong to).
#
# @example
#   tenant_user = TenantUser.create!(tenant: tenant, user: user, role: :admin)
#
class TenantUser < ApplicationRecord
  acts_as_tenant :tenant

  include HasTypeId
  has_typeid :tnu

  ROLES = { member: "member", admin: "admin" }.freeze

  # A forgotten membership keeps its row, since authored content points at
  # it, but loses its user. No tenant query may reach it, or a name could
  # still be derived from the login's email.
  default_scope { where(forgotten_at: nil) }

  belongs_to :tenant
  belongs_to :user, optional: true
  belongs_to :person, optional: true

  enum :role, ROLES, default: :member

  # A membership with no person whose login's address names a person who has
  # left its tenant. Without it, the leaver would keep their access through
  # it. The unique index on a tenant's addresses means no one admitted there
  # can hold the same one.
  LEAVER_ADDRESS = <<~SQL.squish.freeze
    EXISTS (SELECT 1 FROM users login JOIN people leaver ON LOWER(leaver.email) = LOWER(login.email)
            WHERE login.id = tenant_users.user_id AND leaver.tenant_id = tenant_users.tenant_id
              AND leaver.status = 'inactive' AND leaver.forgotten_at IS NULL)
  SQL

  # A membership with no person tied to one the tenant no longer admits, or
  # to one whose row is gone. The tie names who the membership stood for
  # before it lost its person, so their leaving reaches it whatever address
  # its login has now.
  # @param person_ids [Array<String>]
  # @return [Array<Array(String, String)>] each person id with the id of a membership linked or tied to them
  def self.reaching(person_ids)
    where(person_id: person_ids).pluck(:person_id, :id) +
      where(person_id: nil, tied_person_id: person_ids).pluck(:tied_person_id, :id)
  end

  TIED_FOR_GOOD = <<~SQL.squish.freeze
    tenant_users.person_id IS NULL AND tenant_users.tied_person_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM people tied WHERE tied.id = tenant_users.tied_person_id AND tied.forgotten_at IS NULL)
  SQL

  NO_ONE_HERE = "This account belongs to someone who is no longer here, so it can't be changed."
  NO_PERSON_YET = "This account has no person here yet, so it can't hold framework roles. " \
                  "It gets one when it signs in, unless another account already holds the person with its email."
  LEFT_ADDRESS = "The person whose email this account signs in with has left, so it can't sign in here. " \
                 "Link it to someone here to let it back in."
  NO_PERSON_TIED = "This account has no person here yet, so it can't hold framework roles. " \
                   "It links to the person it stood for once their email matches the one it signs in with."

  TIED_TO_UNADMITTED = <<~SQL.squish.freeze
    tenant_users.person_id IS NULL AND tenant_users.tied_person_id IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM people tied WHERE tied.id = tenant_users.tied_person_id
        AND tied.status = 'active' AND tied.forgotten_at IS NULL)
  SQL

  # Memberships whose person the tenant still admits (see Person::ADMITTED),
  # or that have no person yet, no leaver's address and no tie to anyone the
  # tenant no longer admits. Subqueries, never a
  # join: the association's join would carry the current tenant and drop
  # other tenants' people, and through an eager_load or joins Rails moves a
  # joined table's conditions into its ON clause, which would let every
  # membership through.
  scope :admitted, lambda {
    where(person_id: nil).where.not(Arel.sql(LEAVER_ADDRESS)).where.not(Arel.sql(TIED_TO_UNADMITTED))
      .or(where(person_id: Person.unscoped.where(Person::ADMITTED).select(:id)))
  }

  # The admitted admins: the one count a marked leaving and
  # {HrisSyncIssue.check_no_admin} both use.
  #
  # @param leaving [ActiveRecord::Relation, nil] logins whose leaving is being weighed, left out of the count
  # @return [ActiveRecord::Relation<TenantUser>]
  def self.admitted_admins(leaving: nil)
    admins = admitted.where(role: :admin)
    leaving ? admins.where.not(user_id: leaving).or(admins.where(user_id: nil)) : admins
  end

  # The tenant's one admitted admin, while at least one other admitted member
  # has a person: who {HrisSyncIssue.check_one_admin} tells and the members
  # page addresses.
  #
  # @return [TenantUser, nil]
  def self.sole_admin
    admins = admitted_admins.limit(2).to_a
    sole = admins.first if admins.one?
    sole if sole && admitted.where.not(person_id: nil).where.not(id: sole.id).exists?
  end

  validates_uniqueness_to_tenant :user_id
  validates :role, presence: true
  validates :user, presence: true, unless: -> { forgotten_at.present? }

  after_destroy_commit { ApplicationCable::Connection.disconnect_nonmembers([ user_id ]) if user_id }
  after_destroy_commit { ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.check_no_admin } }

  # Ensures this TenantUser has a linked Person — the invariant that lets
  # domain-authored columns (e.g. framework_suggested_edits.author_id) be
  # foreign keys to people(id). Returns the linked Person.
  #
  # Tries email-match first (e.g. HRIS-imported employees), falls back to
  # creating a minimal Person so seeds, invites, and first logins always
  # produce a resolvable author. Idempotent.
  #
  # Called from ApplicationController (web request) and db/seeds.rb.
  #
  # A membership tied to someone the tenant no longer admits gets no person:
  # linking one would admit it again. Only {Person#ensure_user!} or an
  # admin's link brings it back, and only while its tied person has left.
  # One tied to someone admitted links only to that person, once the login's
  # address finds them; until then it stays tied with no person, as a new one
  # would outlive the tie.
  #
  # @return [Person, nil] nil for a membership refused for its tie, or tied to
  #   someone its login's address doesn't find
  def ensure_person!
    return person if person_id.present?
    return if refused_for_tie?

    ActsAsTenant.with_tenant(tenant) do
      transaction(requires_new: true) do
        repository = OrgGraph::Repository.new
        repository.lock_structure(shared: true)
        # A link, or an unlink that ties it afresh, may have landed since this row was loaded.
        linked_id, tie = TenantUser.unscoped.where(id:).pick(:person_id, :tied_person_id)
        return reload.person if linked_id
        if tie
          repository.lock_person(tie)
          return if TenantUser.unscoped.where(id:).where(Arel.sql(TIED_TO_UNADMITTED)).exists?
          return unless Person.unscoped.where(tenant_id:, id: tie).exists?([ "LOWER(email) = ?", user.email.downcase ])
        end
        linked = Person.create_or_find_by!(tenant: tenant, email: user.email) do |p|
          p.name = self.class.derive_person_name(user.email)
          p.status = "active"
        end
        record_in_org_graph(linked) if people_projected?
        link_to!(linked, match: :sign_in)
      rescue AccountGrants::Aggregate::MembershipRefused, AccountGrants::Aggregate::TieChanged
        raise ActiveRecord::Rollback
      end
    end
  end

  # Why {#ensure_person!} gave this membership no person, for an admin.
  #
  # @return [String]
  def no_person_reason
    return NO_ONE_HERE if reload.refused_for_tie?
    return LEFT_ADDRESS if left_address?

    tied_person_id ? NO_PERSON_TIED : NO_PERSON_YET
  end

  # Why an account has no person, for the admin looking at it: :ended when
  # its tie names someone forgotten or gone, :refused when it names someone
  # who has left, :left_address when its login's address names someone who
  # has left, :tied when it waits for the person it stood for to carry its
  # address, and :waiting otherwise.
  #
  # @return [Symbol] :ended, :refused, :left_address, :tied or :waiting
  def no_person_state
    return :ended if TenantUser.unscoped.where(id:).where(Arel.sql(TIED_FOR_GOOD)).exists?
    return :refused if refused_for_tie?

    return :left_address if left_address?

    tied_person_id ? :tied : :waiting
  end

  # @return [Boolean] whether the login's address names someone who has left
  def left_address?
    TenantUser.unscoped.where(id:).where(Arel.sql(LEAVER_ADDRESS)).exists?
  end

  # @return [Boolean]
  def refused_for_tie?
    tied_person_id.present? && TenantUser.unscoped.where(id:).where(Arel.sql(TIED_TO_UNADMITTED)).exists?
  end

  # Links the account to its person through the grants stream, whose
  # projection writes `person_id` before this returns.
  #
  # @param person [Person]
  # @param match [Symbol, String] one of {AccountGrants::Aggregate::MATCHES}
  # @param linked_by_id [String, nil] person_id of the actor
  # @param linked_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @return [Person]
  # @raise [AccountGrants::Aggregate::LinkTaken] when the account or the person is linked elsewhere
  # @raise [AccountGrants::Aggregate::PersonForgotten] when the person was forgotten
  # @raise [AccountGrants::Aggregate::PersonLeft] when the person has left
  # @raise [AccountGrants::Aggregate::AccountGone] when this account has ended, or another login now holds it
  def link_to!(person, match:, linked_by_id: nil, linked_by_user_id: nil, as_platform_admin: false, acting_account_id: nil)
    AccountGrants::CommandHandler.new.link_account(self, person, match:, linked_by_id:, linked_by_user_id:, as_platform_admin:, acting_account_id:)
    self.person = person
    clear_attribute_changes(%i[person_id])
    person
  end

  # Derives a human-readable placeholder name from an email address by
  # splitting the local part on `.`, `_`, `-`, `+` and titleizing.
  #
  # @param email [String]
  # @return [String]
  def self.derive_person_name(email)
    local = email.to_s.split("@", 2).first.to_s.split("+", 2).first.to_s
    parts = local.split(/[._\-]/).reject(&:empty?)
    parts.map(&:capitalize).join(" ").presence || email
  end

  private

  # Read from the database: the tenant may have been loaded before a cut-over.
  # A cut-over takes the structure's lock exclusively, so the
  # answer holds while this sign-in shares it.
  def people_projected?
    ActiveRecord::Base.uncached do
      Tenant.where(id: tenant_id).where.not(org_graph_people_projected_at: nil).exists?
    end
  end

  # A tenant cut over to the Org Graph projects its people's columns from
  # their streams, so a person who has none starts one from their row. The
  # system records them, as it creates their row: most calls come from a
  # member's own first sign-in, and only an admin or an Org Graph editor may
  # record a person.
  #
  # A refused recording is reported and the link kept, so it never fails a
  # sign-in. The row keeps its values, since a rebuild leaves anyone with no
  # stream alone, and the next HRIS sync records a person it supplies. One a
  # rebuild refused is recorded by a job once the rebuild ends, queued only
  # once the sign-in commits, as the queue keeps its own database.
  def record_in_org_graph(person)
    transaction(requires_new: true) do
      next if Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: tenant)).first

      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .record_person(person.id, **OrgGraph::PeopleCutover.row_facts(person, on: tenant.today))
    end
  rescue ProjectionVersion::Rebuilding
    ActiveRecord.after_all_transactions_commit do
      Rails.error.handle(context: { tenant_id: tenant.id, person_id: person.id }) do
        OrgGraph::RecordSignedInPersonJob.perform_later(tenant, person.id) { |job| raise job.enqueue_error if job.enqueue_error }
      end
    end
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { tenant_id: tenant.id, person_id: person.id })
  end
end
