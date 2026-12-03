# frozen_string_literal: true

# A live stream inside one tenant. The tenant is the first part of every name,
# so the subscriber's membership is found without trusting anything the
# browser sends, and the check then runs under that tenant like a request.
class Live::TenantChannel < Live::Channel
  private

  def entitled?
    tenant_id, *record_ids = @parts
    membership = ActsAsTenant.without_tenant { listener.admitted_tenant_users.find_by(tenant_id:) }
    return false unless membership

    ActsAsTenant.with_tenant(membership.tenant) do
      permitted?(AuthorizationContext.new(user: listener, tenant_user: membership, person: membership.person),
                 *record_ids)
    end
  end

  # @param context [AuthorizationContext] the subscriber in the stream's tenant
  # @param record_ids [Array<String>] the name's parts after the tenant
  # @return [Boolean]
  def permitted?(context, *record_ids) = raise(NotImplementedError)
end
