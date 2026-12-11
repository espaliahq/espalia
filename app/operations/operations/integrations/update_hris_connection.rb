# frozen_string_literal: true

# Saves the HRIS connection's settings and credentials in one write.
#
# Web only: the inputs hold an API token and a webhook secret, which must never
# pass through an MCP client. A level field the admin newly chooses is checked
# against the catalogue the stored credentials read, before anything is
# written; a field stored before that check stays until the admin changes it,
# and the sync reports it instead of reading it.
class Operations::Integrations::UpdateHrisConnection < Operations::Base
  description "Save the HRIS connection's provider, sync setting, level field and credentials."
  category :write
  mcp false

  parameter :provider, String
  parameter :sync_enabled, String
  parameter :level_field_id, String, schema: { description: "Blank clears it; absent keeps the stored one." }
  parameter :service_user_id, String
  parameter :api_token, String
  parameter :webhook_secret, String

  def policy_check
    authorize :integrations, :update_hris_connection?
  end

  # @return [Tenant]
  # @raise [Operations::Base::ParameterError] when the level field is newly
  #   chosen and the HRIS catalogue refuses it or can't be read
  # @raise [ActiveRecord::RecordInvalid] when the settings don't validate
  def perform
    tenant = ActsAsTenant.current_tenant
    settings = { provider: params[:provider].to_s.strip.presence, sync_enabled: params[:sync_enabled] }
    unless params[:level_field_id].nil?
      settings[:level_field_id] = params[:level_field_id].strip.presence
      require_selectable_level_field!(tenant, settings[:level_field_id])
    end

    tenant.update_hris!(settings:, **params.slice(:service_user_id, :api_token, :webhook_secret))
    tenant
  end

  private

  def require_selectable_level_field!(tenant, field_id)
    return if field_id.nil? || field_id == tenant.hris_config.level_field_id

    unless tenant.hris_config.connected?(tenant)
      raise ParameterError, "Save the connection first, then choose its level field."
    end

    Hris::BaseAdapter.for(tenant).selectable_field!(field_id)
  rescue Hris::FieldRefused => e
    raise ParameterError, "Level field: #{e.message}"
  rescue Hris::Hibob::Errors::AuthenticationError
    raise ParameterError, "The HRIS refused the stored credentials, so the level field can't be checked."
  rescue Hris::Hibob::Errors::Error
    raise ParameterError, "The HRIS's field list can't be read just now, so the level field can't be checked. Try again in a minute."
  end
end
