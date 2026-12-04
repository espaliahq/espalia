# frozen_string_literal: true

# Ends the MCP access that logins kept from before their tenant stopped
# admitting them, from the days when leaving only refused it at use time.
# Each membership is read again under the login's lock, so anyone the tenant
# admits by then keeps theirs.
#
# @example
#   LeaverMcpAccessSweep.new(write: true).call
class LeaverMcpAccessSweep
  # @!attribute outcome
  #   @return [Symbol] :ended, :would_end, :admitted, or :gone when the
  #     membership was forgotten or removed meanwhile
  Result = Data.define(:tenant_id, :user_id, :linked, :tokens, :outcome)

  # @param write [Boolean] false to report without changing anything
  def initialize(write: false)
    @write = write
  end

  # @return [Array<Result>]
  def call
    candidates.map do |id, tenant_id, user_id, person_id|
      ActiveRecord::Base.transaction do
        account = User.lock(User::CREDENTIALS_LOCK).find(user_id)
        tokens = live(Mcp::AccessToken, user_id, tenant_id).count
        result = Result.new(tenant_id:, user_id:, linked: person_id.present?, tokens:, outcome: :would_end)
        next result.with(outcome: :gone) unless memberships.where(id:, user_id:).exists?
        next result.with(outcome: :admitted) if memberships.admitted.where(id:).exists?
        next result unless @write

        account.end_mcp_access!(tenant: Tenant.find(tenant_id))
        result.with(outcome: :ended)
      end
    end
  end

  private

  # Memberships the tenant doesn't admit, holding a token, a grant or a call
  # awaiting approval there.
  def candidates
    held = [ live(Mcp::AccessToken), live(Mcp::AccessGrant) ].flat_map { it.distinct.pluck(:resource_owner_id, :tenant_id) } +
           ActsAsTenant.without_tenant { Mcp::PendingApproval.pending.distinct.pluck(:user_id, :tenant_id) }
    held = held.to_set
    refused_ids.order(:tenant_id, :user_id).pluck(:id, :tenant_id, :user_id, :person_id)
               .select { |_, tenant_id, user_id, _| held.include?([ user_id, tenant_id ]) }
  end

  def refused_ids
    memberships.where.not(user_id: nil).where.not(id: TenantUser.admitted.select(:id))
  end

  def memberships = ActsAsTenant.without_tenant { TenantUser.all }

  def live(model, user_id = nil, tenant_id = nil)
    scope = model.where("revoked_at IS NULL OR revoked_at > ?", Time.current)
    user_id ? scope.where(resource_owner_id: user_id, tenant_id:) : scope
  end
end
