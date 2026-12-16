# frozen_string_literal: true

namespace :hris do
  desc "Print each connected tenant's stored HRIS field ids with their category, type and whether a level or fact may use them, and count the stored fields of tenants it can't check. Reads no one's values."
  task stored_fields: :environment do
    refused = 0
    unread = 0
    unchecked = 0
    read = 0
    Tenant.find_each do |tenant|
      config = tenant.hris_config
      unless config.connected?(tenant)
        # A cleared provider leaves its fact and level rows behind, still naming its fields.
        providers = ([ config.provider ] + HrisConfig::PROVIDERS).compact_blank.uniq
        count = providers.flat_map { Hris::StoredFieldReport.stored(tenant, it) }.uniq.size
        if count.positive?
          puts "[#{tenant.id}] not connected (provider: #{config.provider.presence || "none"}): #{count} stored field(s) not checked"
          unchecked += 1
        end
        next
      end

      report = Hris::StoredFieldReport.new(tenant)
      report.lines.each { puts "[#{tenant.id}] #{it}" }
      refused += report.rows.count { !it.selectable? }
      read += 1
    rescue => e
      # The class alone: an HRIS error's message can carry a response body.
      puts "[#{tenant.id}] failed: #{e.class}"
      unread += 1
    end
    if read.zero? && unread.zero? && unchecked.positive?
      summary = "No connected tenant was read"
    else
      summary = "#{refused} stored field(s) would be refused"
      summary += " among the tenants read" if unread.positive? || unchecked.positive?
    end
    summary += "; #{unread} tenant(s) could not be read" if unread.positive?
    summary += "; #{unchecked} tenant(s) not connected, so not checked" if unchecked.positive?
    puts summary
  end
end
