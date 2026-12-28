# frozen_string_literal: true

namespace :org_graph do
  desc "Hand each configured HRIS the person facts it supplies by default. Safe to re-run; predeploy runs it."
  task claim_hris_facts: :environment do
    AuditMetadata.with(acting_via: :system) do
      AuditMetadata.wrap_event_store do
        Tenant.find_each do |tenant|
          next unless tenant.hris_config.configured?(tenant)

          claimed = tenant.claim_hris_facts!
          puts "[#{tenant.id}] #{claimed.any? ? "claimed #{claimed.join(", ")}" : "nothing new to claim"}"
        rescue => e
          # One tenant's stream must not block a deploy for every tenant. Its
          # sync reports each refused person until a later run or save claims.
          Rails.error.report(e, handled: true, context: { tenant_id: tenant.id })
          puts "[#{tenant.id}] failed: #{ErrorReportLog.describe(e)}"
        end
      end
    end
  end

  desc "Count each tenant's open memberships in retired units. APPLY=1 closes them as a retirement does."
  task stranded_memberships: :environment do
    apply = ENV["APPLY"] == "1"
    AuditMetadata.with(acting_via: :system) do
      AuditMetadata.wrap_event_store do
        Tenant.find_each do |tenant|
          stranded = OrgGraph::StrandedMemberships.new(tenant)
          count = stranded.count
          unless apply && count.positive?
            puts "[#{tenant.id}] #{count} stranded"
            next
          end

          outcome = stranded.close!
          puts "[#{tenant.id}] #{count} stranded: #{outcome.ended} ended, #{outcome.moved} moved, " \
               "#{outcome.skipped} already closed, #{outcome.failed} failed, #{outcome.left_open} left open, " \
               "#{outcome.unrecorded} without a retirement record"
        rescue ProjectionVersion::Rebuilding
          puts "[#{tenant.id}] skipped: the member list or the structure is being rebuilt; run this again once it ends"
        rescue => e
          # The class alone: a message can name a person.
          Rails.error.report(e, handled: true, context: { tenant_id: tenant.id })
          puts "[#{tenant.id}] failed: #{e.class}"
        end
      end
    end
  end

  namespace :taxonomy do
    desc "Report each tenant's structures, units sitting where their kind may not, and kind changes dated out of order. Fails on a misplaced unit."
    task check: :environment do
      misplaced = Tenant.find_each.sum do |tenant|
        structures, units, dates = ActsAsTenant.with_tenant(tenant) do
          OrgGraph::TaxonomyCheck.new.then { [ it.structures, it.misplaced, it.out_of_order ] }
        end
        puts "[#{tenant.id}] #{structures} #{"structure".pluralize(structures)}, " \
             "#{units.size} misplaced #{"unit".pluralize(units.size)}, " \
             "#{dates.size} #{"change".pluralize(dates.size)} to the kinds dated out of order"
        (units + dates).each { |line| puts "  #{line}" }
        units.size
      end
      abort "Move the misplaced units before kinds state their rules." if misplaced.positive?
    end
  end
end
