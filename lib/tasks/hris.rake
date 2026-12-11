# frozen_string_literal: true

namespace :hris do
  desc "Print each tenant's stored HRIS field ids with their category, type and whether a level or fact may use them. Reads no one's values."
  task stored_fields: :environment do
    refused = 0
    Tenant.find_each do |tenant|
      next unless tenant.hris_config.configured?(tenant)

      report = Hris::StoredFieldReport.new(tenant)
      report.lines.each { puts "[#{tenant.id}] #{it}" }
      refused += report.rows.count { !it.selectable? }
    rescue => e
      # The class alone: an HRIS error's message can carry a response body.
      puts "[#{tenant.id}] failed: #{e.class}"
    end
    puts "#{refused} stored field(s) would be refused"
  end
end
