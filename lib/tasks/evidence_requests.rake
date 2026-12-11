# frozen_string_literal: true

# Closes the pending requests to people forgotten before
# [#764](https://github.com/espaliahq/espalia/issues/764), as the erase now does. Output is tenant ids and counts only.
namespace :evidence do
  namespace :requests do
    namespace :forgotten_requestees do
      desc "Count the pending requests to forgotten people each tenant would close. Changes nothing."
      task dry_run: :environment do
        Tenant.find_each do |tenant|
          count = ActsAsTenant.with_tenant(tenant) { PersonDevelopment::SyncHandlers::ForgottenRequesteeSync.left_open.count }
          puts "[#{tenant.id}] would close #{count}"
        end
      end

      desc "Close the pending requests to forgotten people, recording each on its own stream. Safe to rerun."
      task close: :environment do
        AuditMetadata.with(acting_via: :system, correlation_id: SecureRandom.uuid) do
          Tenant.find_each do |tenant|
            closed = ActsAsTenant.with_tenant(tenant) do
              AuditMetadata.wrap_event_store { PersonDevelopment::SyncHandlers::ForgottenRequesteeSync.close_left_open }
            end
            puts "[#{tenant.id}] closed #{closed}"
          end
        end
      end
    end
  end
end
