# frozen_string_literal: true

# Map one HRIS job title to a framework role (#436).
#
# The title moves out of whichever mapping held it before, so this is both
# "add" and "edit". The level either is each person's own (`level_ordinal`
# omitted) or is fixed for everyone holding the title.
#
# Nothing is reassigned here — the next sync applies the mapping. The result
# says what that sync will do to each person holding the title.
#
# Approval is :in_app: a mapping moves people between career ladders, and
# the mcp-server.md cheat sheet puts tenant settings behind the in-app gate.
class Operations::Integrations::MapHrisTitle < Operations::Base
  include Operations::Integrations::HrisTitlePreview

  description "Map an HRIS job title to a framework role, replacing any mapping it had. Omit " \
              "level_ordinal to use each person's current level: the Org Graph level fact once the " \
              "workspace's people are fed to it, else the HRIS level field. Omitting it is allowed only " \
              "while the workspace's HRIS connection has a level field set. Pass one to fix the level for everyone with that title. Applied by the next HRIS " \
              "sync; the result previews what that sync will do to each person holding the title, " \
              "with hris_level as their current level."
  category :write
  approval :in_app

  MAX_TITLE_LENGTH = 200

  parameter :title,               String,  required: true, allow_blank: false
  parameter :framework_role_code, String,  required: true, allow_blank: false
  parameter :level_ordinal,       Integer

  def policy_check
    authorize :integrations, :update_role_mappings?
  end

  # @return [Hash] the title, the mapping it now resolves to, and the
  #   people the next sync will assign or move
  def perform
    title = params[:title].strip
    validate_title!(title)
    role = find_role!
    validate_level!(role)

    tenant = ActsAsTenant.current_tenant
    with_levels_readable(tenant) do
      save_hris_config!(tenant) do |config|
        config.map_title(title, framework_role_code: role.code, level_ordinal: params[:level_ordinal])
      end

      {
        title: title,
        mapping: mapping_payload(tenant.hris_config.mapping_for(title), tenant),
        people: people_payload(rows_for_title(tenant, title))
      }
    end
  end

  private

  def validate_title!(title)
    return if title.length <= MAX_TITLE_LENGTH

    raise ParameterError, "title: must be #{MAX_TITLE_LENGTH} characters or fewer"
  end

  def find_role!
    resolution.role_for(params[:framework_role_code].strip) ||
      raise(ParameterError, "framework_role_code: no framework role has the code '#{params[:framework_role_code]}'")
  end

  def validate_level!(role)
    ordinal = params[:level_ordinal]

    if ordinal.nil?
      return if ActsAsTenant.current_tenant.hris_config.level_field_id.present?

      raise ParameterError,
        "level_ordinal: required, because this workspace's HRIS has no level field to read each person's level from"
    end

    return if resolution.level_ordinals_by_role_code.fetch(role.code, []).include?(ordinal)

    raise ParameterError, "level_ordinal: #{role.code} has no level #{ordinal}"
  end

  def resolution
    @resolution ||= Integrations::HrisTitleResolution.new(ActsAsTenant.current_tenant)
  end
end
