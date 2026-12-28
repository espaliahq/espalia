# frozen_string_literal: true

# Settings for the HRIS connection: provider, sync options and credentials.
#
# The page itself is {Tenant::IntegrationsController#show} (id "hris").
# The save is {Operations::Integrations::UpdateHrisConnection}, which keeps
# itself off MCP because the form holds an API token and a webhook secret.
class Tenant::HrisConnectionsController < ApplicationController
  include HrisPage

  # PATCH /tenant/integrations/hris/connection
  def update
    authorize :integrations, :update_hris_connection?

    Operations::Integrations::UpdateHrisConnection.call(context: pundit_user, params: connection_params)
    redirect_to tenant_integration_path("hris"), notice: "HRIS connection saved.", status: :see_other
  rescue Operations::Base::ParameterError => e
    render_hris_page(errors: [ e.message ], status: :unprocessable_content)
  rescue ActiveRecord::RecordInvalid => e
    render_hris_page(errors: setting_errors(e.record), status: :unprocessable_content)
  end

  # DELETE /tenant/integrations/hris/connection
  def destroy
    authorize :integrations, :disconnect_hris?

    current_tenant.disconnect_hris!
    redirect_to tenant_integration_path("hris"), status: :see_other,
                notice: "HRIS disconnected. The credentials are gone and the sync is off; the mappings are kept."
  end

  private

  # The field-level messages ("Provider is not included in the list") live on
  # the config, not on the tenant, whose own message is only "is invalid".
  def setting_errors(tenant)
    config = tenant.hris_config
    config.valid?
    messages = config.errors.full_messages
    messages.presence || tenant.errors.full_messages
  end

  # A form whose level field picker failed to render posts no level field;
  # that keeps the stored one rather than clearing it. A blank credential keeps
  # the stored value.
  def connection_params
    keys = %i[provider level_field_id sync_enabled service_user_id api_token webhook_secret]
    permitted = params.expect(hris_connection: keys).to_h.symbolize_keys
    permitted.transform_values { |value| value.is_a?(String) ? value : nil }
             .reverse_merge(level_field_id: nil)
  end

  def current_tenant
    ActsAsTenant.current_tenant
  end
end
