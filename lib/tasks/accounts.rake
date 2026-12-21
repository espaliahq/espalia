# frozen_string_literal: true

# Operator tasks for logins. Output is counts, and each login's id and outcome; never an address.
namespace :accounts do
  desc "Settle logins whose address no longer matches their person's. Dry unless WRITE=1."
  task settle_addresses: :environment do
    write = ENV["WRITE"] == "1"
    results = AuditMetadata.with(acting_via: :system) { LoginAddressRepair.new(write:).call }

    puts write ? "Settled:" : "Dry run, nothing changed. Would settle:"
    results.group_by(&:outcome).sort.each { |outcome, rows| puts "  #{outcome}: #{rows.size}" }
    grants = ->(counts) { counts.map { |grant, count| "#{grant} #{count}" }.join(", ") }
    reasons = { last_admin: "it is the only admin able to sign in somewhere",
                still_linked: "it is still linked where its address is its person's" }
    results.each do |row|
      detail = if row.outcome == :failed
        ": #{row.error}"
      elsif reasons.key?(row.outcome)
        ": refused, as #{reasons[row.outcome]}"
      else
        parts = [ ("#{write ? 'left' : 'would leave'} it holding, with no person: #{grants.(row.stranded)}. Grant them again if still wanted." if row.stranded.any?),
                  ("#{write ? 'Ended' : 'Would end'} the memberships a leaver holding its old address refuses, which held: #{grants.(row.ending)}." if row.ending.any?) ].compact
        ": #{parts.join(' ')}" if parts.any?
      end
      puts "  #{row.outcome} #{row.user_id}#{detail}"
    end
    puts "  none" if results.empty?
    abort "#{results.count { it.outcome == :failed }} login(s) failed; the rest are listed above." if results.any? { it.outcome == :failed }
  end

  desc "End the MCP access logins kept in tenants that no longer admit them. Dry unless WRITE=1."
  task end_leaver_mcp_access: :environment do
    write = ENV["WRITE"] == "1"
    results = AuditMetadata.with(acting_via: :system) { LeaverMcpAccessSweep.new(write:).call }

    puts write ? "Results:" : "Dry run, nothing changed. Would end:"
    results.group_by(&:outcome).sort.each do |outcome, rows|
      puts "  #{outcome}: #{rows.size} login(s), #{rows.sum(&:tokens)} live token(s)"
    end
    results.each do |row|
      puts "  #{row.outcome} tenant #{row.tenant_id} login #{row.user_id} (#{row.linked ? 'linked' : 'no person'}): #{row.tokens} token(s)"
    end
    puts "  none" if results.empty?
  end
end
