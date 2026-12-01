# frozen_string_literal: true

# Operator tasks for logins. Output is counts and login ids only.
namespace :accounts do
  desc "Settle logins whose address no longer matches their person's. Dry unless WRITE=1."
  task settle_addresses: :environment do
    write = ENV["WRITE"] == "1"
    results = AuditMetadata.with(acting_via: :system) { LoginAddressRepair.new(write:).call }

    puts write ? "Settled:" : "Dry run, nothing changed. Would settle:"
    results.group_by(&:outcome).sort.each { |outcome, rows| puts "  #{outcome}: #{rows.size}" }
    reasons = { last_admin: "it is the only admin able to sign in somewhere",
                still_linked: "it is still linked where its address is its person's" }
    results.each do |row|
      if row.outcome == :failed
        puts "  failed #{row.user_id}: #{row.error}"
      elsif reasons.key?(row.outcome)
        puts "  refused #{row.user_id}: #{reasons[row.outcome]}"
      elsif row.stranded.any?
        grants = row.stranded.map { |grant, count| "#{grant} #{count}" }.join(", ")
        puts "  #{write ? 'left' : 'would leave'} #{row.user_id} holding, with no person: #{grants}. Grant them again if still wanted."
      end
    end
    puts "  none" if results.empty?
    abort "#{results.count { it.outcome == :failed }} login(s) failed; the rest were #{write ? "settled" : "checked"}." if results.any? { it.outcome == :failed }
  end
end
