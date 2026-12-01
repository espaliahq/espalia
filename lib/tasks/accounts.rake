# frozen_string_literal: true

# Operator tasks for logins. Output is counts, and each login's id and outcome; never an address.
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
      detail = if row.outcome == :failed
        ": #{row.error}"
      elsif reasons.key?(row.outcome)
        ": refused, as #{reasons[row.outcome]}"
      elsif row.stranded.any?
        grants = row.stranded.map { |grant, count| "#{grant} #{count}" }.join(", ")
        ": #{write ? 'left' : 'would leave'} it holding, with no person: #{grants}. Grant them again if still wanted."
      end
      puts "  #{row.outcome} #{row.user_id}#{detail}"
    end
    puts "  none" if results.empty?
    abort "#{results.count { it.outcome == :failed }} login(s) failed; the rest are listed above." if results.any? { it.outcome == :failed }
  end
end
