# frozen_string_literal: true

# Operator tasks for logins. Output is counts and login ids only.
namespace :accounts do
  desc "Settle logins whose address no longer matches their person's. Dry unless WRITE=1."
  task settle_addresses: :environment do
    write = ENV["WRITE"] == "1"
    results = AuditMetadata.with(acting_via: :system) { LoginAddressRepair.new(write:).call }

    puts write ? "Settled:" : "Dry run, nothing changed. Would settle:"
    results.group_by(&:outcome).sort.each { |outcome, rows| puts "  #{outcome}: #{rows.size}" }
    results.select { LoginAddressRepair::REFUSED.include?(it.outcome) }.each do |row|
      reason = row.outcome == :last_admin ? "it is the only admin able to sign in somewhere" : "it is still linked where its address is its person's"
      puts "  refused #{row.user_id}: #{reason}"
    end
    puts "  none" if results.empty?
  end
end
