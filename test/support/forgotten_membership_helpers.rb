# frozen_string_literal: true

# Forgets an account's membership the way the Org Graph does: the person leaves, and an admin
# forgets them, which clears the membership's login.
module ForgottenMembershipHelpers
  HrisShowingNobody = Struct.new(:active_external_ids)

  def forget_membership!(membership)
    tenant = membership.tenant
    ActsAsTenant.with_tenant(tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      person = create(:person, tenant:, hris_source: "hibob", external_id: "hb-#{membership.id}")
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(person.id, provider: "hibob", effective_on: "2026-01-01", employment_status: "employed")
      handler.sync_person(person.id, provider: "hibob", effective_on: "2026-01-01", employment_status: "left", left_on: "2026-02-01")
      membership.update!(person:)

      admin = create(:tenant_user, tenant:, role: :admin)
      requester = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
      OrgGraph::Forgetting.new(tenant, hris: HrisShowingNobody.new([])).forget(person.id, requested_by: requester, before_due: true)
    end
  end
end
