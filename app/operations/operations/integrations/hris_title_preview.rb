# frozen_string_literal: true

# Describes what the next HRIS sync will do to the people holding one title —
# the shared payload shape of the three HRIS title operations.
module Operations::Integrations::HrisTitlePreview
  private

  # @param rows [Array<Integrations::HrisPersonRow>]
  # @return [Array<Hash>]
  def people_payload(rows)
    rows.map do |row|
      {
        person_id: row.person.id,
        name: row.person.name,
        hris_level: row.level_ordinal,
        current_assignment: row.assignment ? row.assigned_label : nil,
        next_sync_assignment: row.target_label,
        status: row.status.to_s
      }
    end
  end

  # @param mapping [HrisRoleMapping, nil]
  # @param tenant [Tenant]
  # @return [Hash, nil]
  def mapping_payload(mapping, tenant)
    return nil if mapping.nil?

    {
      framework_role_code: mapping.framework_role_code,
      level_ordinal: mapping.level_ordinal,
      level_source: level_source(mapping, tenant)
    }
  end

  def level_source(mapping, tenant)
    return "fixed" if mapping.level_ordinal
    return "org_graph" if tenant.person_development_fed?

    "hris_level_column"
  end

  # Active HRIS people currently holding `title`, resolved against the
  # tenant's mappings as they stand now.
  #
  # @return [Array<Integrations::HrisPersonRow>]
  def rows_for_title(tenant, title)
    Integrations::HrisTitleResolution.new(tenant).title(title)&.rows || []
  end

  # Saves and previews under one hold, so a mapping is never saved behind a
  # preview that can't be read.
  def with_levels_readable(tenant, &) = OrgGraph::PersonLevels.while_readable(tenant, &)

  # Saves the tenant's HRIS config under a row lock. A validation failure
  # is the caller's input, so it leaves as a ParameterError (-32602 over MCP)
  # rather than an internal error.
  def save_hris_config!(tenant)
    tenant.with_lock do
      yield tenant.hris_config
      tenant.save!
    end
  rescue ActiveRecord::RecordInvalid => e
    # The tenant only says "Hris config is invalid"; the config says why.
    reasons = tenant.hris_config.errors.full_messages.presence || e.record.errors.full_messages
    raise Operations::Base::ParameterError, reasons.to_sentence
  end
end
