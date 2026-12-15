# frozen_string_literal: true

namespace :hris do
  desc "Print each tenant's stored HRIS field ids with their category, type and whether a level or fact may use them. Reads no one's values."
  task stored_fields: :environment do
    refused = 0
    unread = 0
    unchecked = 0
    Tenant.find_each do |tenant|
      unless tenant.hris_config.connected?(tenant)
        count = Hris::StoredFieldReport.stored(tenant, tenant.hris_config.provider).size
        if count.positive?
          puts "[#{tenant.id}] not connected: #{count} stored field(s) not checked"
          unchecked += 1
        end
        next
      end

      report = Hris::StoredFieldReport.new(tenant)
      report.lines.each { puts "[#{tenant.id}] #{it}" }
      refused += report.rows.count { !it.selectable? }
    rescue => e
      # The class alone: an HRIS error's message can carry a response body.
      puts "[#{tenant.id}] failed: #{e.class}"
      unread += 1
    end
    summary = "#{refused} stored field(s) would be refused"
    summary += " among the tenants read" if unread.positive? || unchecked.positive?
    summary += "; #{unread} tenant(s) could not be read" if unread.positive?
    summary += "; #{unchecked} tenant(s) not connected, so not checked" if unchecked.positive?
    puts summary
  end
end
