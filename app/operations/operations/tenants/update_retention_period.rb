# frozen_string_literal: true

# Sets how long the tenant keeps the identifiers of people who have left,
# counted from each one's leaving date. Seven years until a tenant sets
# another period; `never` keeps them for ever.
#
# Approval is :in_app, as for the tenant's other settings. Shortening the
# period only changes who is due; forgetting them is a separate,
# destructive step. So a period that makes more people due turns scheduled
# forgetting off, and turning it back on confirms a fresh count.
class Operations::Tenants::UpdateRetentionPeriod < Operations::Base
  description "Set how many years after a person leaves the active tenant forgets their identifiers " \
              "(default 7), or never forget them."
  category :write
  approval :in_app

  parameter :retention_years, Integer
  parameter :never, :boolean
  forbids_when :retention_years, if: :never, equals: true,
                                 message: "retention_years can't be given with never"

  # @raise [Pundit::NotAuthorizedError] unless the caller is a tenant admin
  def policy_check
    authorize ActsAsTenant.current_tenant, :update_retention_period?, policy_class: TenantPolicy
  end

  # @return [Hash] tenant_id, the period as it now reads (nil for never), and
  #   whether the change turned scheduled forgetting off
  def perform
    years = params[:never] ? nil : params[:retention_years]
    tenant = ActsAsTenant.current_tenant
    result = TenantSettings::CommandHandler.new(tenant).set_retention_period(years, set_by: context.tenant_user)
    { tenant_id: tenant.id, retention_years: result.retention_years,
      scheduled_forgetting_stopped: result.scheduled_forgetting_stopped }
  end

  private

  def check_params!
    years = params[:never] ? nil : params[:retention_years]
    raise ParameterError, "give retention_years, or never: true" if years.nil? && !params[:never]
    return if years.nil? || (1..TenantSettings::Aggregate::MAX_RETENTION_YEARS).cover?(years)

    raise ParameterError, "retention_years must be from 1 to #{TenantSettings::Aggregate::MAX_RETENTION_YEARS}"
  end
end
