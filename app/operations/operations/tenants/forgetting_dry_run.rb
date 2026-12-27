# frozen_string_literal: true

# Who scheduled forgetting would erase today: the leavers whose retention
# period has ended, less anyone the HRIS still shows as employed or starting.
# Ids only, so the answer never names anyone.
#
# Each call is logged with who asked and why, as ids, since knowing who is
# due is itself a step towards forgetting them.
class Operations::Tenants::ForgettingDryRun < Operations::Base
  REASONS = ::OrgGraph::PersonAggregate::FORGETTING_REASONS

  description "Count the leavers the active tenant would forget today, after checking the HRIS, " \
              "and list their person ids. held_back counts those due but kept because they hold the only admin account. " \
              "moved_earlier lists those among them whose leaving date was last moved earlier in Espalia, by hand or from a plan, " \
              "or by a leaving that withdrew a return, " \
              "with the leaving date (left_on) and the date it was moved from (moved_from); it is null while the Org Graph's " \
              "history is being rebuilt, when those dates can't be checked. Erases nothing. " \
              "reason, why you ask, is recorded and doesn't change the answer."
  category :read

  parameter :reason, String, allowed: REASONS

  # @raise [Pundit::NotAuthorizedError] unless the caller is a tenant admin
  def policy_check
    authorize ActsAsTenant.current_tenant, :forget_person?, policy_class: TenantPolicy
  end

  # @return [Hash] tenant_id, the retention_years that decide who is due, count, held_back, person_ids and moved_earlier
  # @raise [ParameterError] when the forgetting key is not set
  def perform
    tenant = ActsAsTenant.current_tenant
    report = self.class.report(tenant, moved_earlier: true)
    Rails.logger.info("[OrgGraph::Forgetting] dry_run tenant=#{tenant.id} requested_by=#{context.tenant_user&.id} " \
                      "reason=#{params[:reason] || 'retention'} count=#{report.count} held_back=#{report.held_back} person_ids=#{report.person_ids.join(',')}")
    { tenant_id: tenant.id, retention_years: report.retention_years, count: report.count, held_back: report.held_back,
      person_ids: report.person_ids, moved_earlier: report.moved_earlier }
  end

  # @param tenant [Tenant]
  # @param moved_earlier [Boolean] whether to list leavers whose leaving date was moved earlier
  # @return [OrgGraph::Forgetting::Report]
  # @raise [ParameterError] when the forgetting key is not set
  def self.report(tenant, moved_earlier: false)
    ::OrgGraph::Forgetting.key!
    ::OrgGraph::Forgetting.new(tenant).dry_run(moved_earlier:)
  rescue ::OrgGraph::Forgetting::KeyMissing => e
    raise ParameterError, e.message
  end
end
