# frozen_string_literal: true

namespace :accounts do
  desc "Before account_flags v3: list per tenant the memberships with no person its rebuild stops admitting. Read-only."
  task tied_memberships: :environment do
    links_and_unlinks = [ AccountGrants::Events::AccountLinkedToPerson, AccountGrants::Events::AccountUnlinkedFromPerson ]
    found = false
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
      Tenant.order(:id).each do |tenant|
        ActsAsTenant.with_tenant(tenant) do
          ties = {}
          links = {}
          Rails.configuration.event_store.read.stream(EventStreamNaming.tenant_account_grants_stream(tenant:)).of_type(links_and_unlinks).each do |event|
            id, person_id, reason = event.data.values_at(:tenant_user_id, :person_id, :reason)
            next links[id] = person_id if event.is_a?(AccountGrants::Events::AccountLinkedToPerson)

            links.delete(id)
            %w[cleared forgotten].include?(reason) ? ties[id] = person_id : ties.delete(id)
          end
          # The deploy's reconcile unlinks, and so ties, a link whose person row is gone.
          TenantUser.where(id: links.keys, person_id: nil).pluck(:id).each { ties[it] = links[it] }
          next if ties.empty?

          # As TenantUser.admitted reads before any tie, so this runs before the migration adds the column.
          personless = TenantUser.where(person_id: nil).where.not(Arel.sql(TenantUser::LEAVER_ADDRESS))
          admitted = personless.or(TenantUser.where(person_id: Person.unscoped.where(Person::ADMITTED).select(:id)))
          kept = Person.unscoped.where(id: ties.values.uniq).where(Person::ADMITTED).pluck(:id).to_set
          refused = personless.where(id: ties.keys).pluck(:id, :role).reject { |id, _role| kept.include?(ties[id]) }
          next if refused.empty?

          found = true
          admins = admitted.where(role: :admin).pluck(:id)
          outcome = if admins.empty? then "it already has no admitted admin"
          elsif (admins - refused.map(&:first)).empty? then "that leaves no admitted admin"
          else "an admitted admin remains"
          end
          puts "[#{tenant.id}] #{refused.size} stop being admitted, #{refused.count { _2 == 'admin' }} of them admins; " \
               "#{outcome}: #{refused.map(&:first).sort.join(', ')}"
        end
      end
      raise ActiveRecord::Rollback
    end
    puts "none" unless found
  end
end
