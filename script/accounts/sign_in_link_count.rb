# frozen_string_literal: true

# Counts, for each tenant by its place in creation order, the accounts whose
# person came from an account link made on sign-in, and of those the ones
# with no Google sign-in recorded, and of those the people who hold nothing
# but the link: no fact an HRIS supplied, no manager and no report, no unit
# membership, and no assessment, evidence or rating. Nothing records a
# password sign-in, so the second count is an upper bound on accounts never
# signed in to. A link held before link events existed was recorded later
# with no match, so a second row per tenant counts those links the same way.
# A one-time check: it reads only, and prints only the counts.
#
#   bin/rails runner script/accounts/sign_in_link_count.rb
module SignInLinkCount
  ESPALIA = OrgGraph::StructureAggregate::ESPALIA
  HELD_BY_PERSON = %w[org_memberships assessment_level_ratings evidence_items evidence_links
                      assessment_cycle_enrollments person_framework_assignments person_development_comments].freeze

  # @param tenant [Tenant]
  # @param match [String, nil] the link's match: "sign_in", or nil for a link
  #   recorded as already held
  # @return [Array(Integer, Integer, Integer)] linked so, of those with no
  #   Google sign-in, and of those whose person holds nothing but the link
  def self.counts(tenant, match: "sign_in")
    ActsAsTenant.with_tenant(tenant) do
      accounts = linked(tenant, match)
      no_google = accounts.reject { |account| account.user&.uid.present? }
      [ accounts.size, no_google.size, no_google.count { |account| bare?(tenant, account.person) } ]
    end
  end

  # @return [Array<TenantUser>] accounts still linked to the person their latest link, of that match, named
  def self.linked(tenant, match)
    streams = [ EventStreamNaming.tenant_account_grants_stream(tenant:), EventStreamNaming.account_grants_stream(tenant:) ]
    last_links = streams.flat_map do |stream|
      Rails.configuration.event_store.read.stream(stream).of_type([ AccountGrants::Events::AccountLinkedToPerson ]).to_a
    end.sort_by(&:timestamp).index_by { it.data[:tenant_user_id] }

    TenantUser.where(id: last_links.keys).includes(:user, :person).select do |account|
      link = last_links[account.id]
      link.data[:match] == match && account.person_id.present? && account.person_id == link.data[:person_id]
    end
  end

  # @return [Boolean] whether the person holds nothing but the account link
  def self.bare?(tenant, person)
    return false if person.nil? || person.external_id.present? || person.hris_source.present? || person.manager_id.present?
    return false if Person.exists?(manager_id: person.id)
    return false if RecordedReportingManager.unscoped.where(tenant_id: tenant.id).where("person_id = :id OR manager_id = :id", id: person.id).exists?
    return false if HELD_BY_PERSON.any? { |table| held?(table, tenant, person) }

    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant:)).each
         .none? { |event| (event.data[:provider] || ESPALIA).to_s != ESPALIA }
  end

  def self.held?(table, tenant, person)
    ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.sanitize_sql([ "SELECT 1 FROM #{table} WHERE tenant_id = ? AND person_id = ? LIMIT 1", tenant.id, person.id ])
    ).present?
  end
end

puts "tenant\tlink\tlinked\tno_google_sign_in\tholds_only_the_link"
Tenant.order(:created_at, :id).each.with_index(1) do |tenant, index|
  puts [ index, "sign_in", *SignInLinkCount.counts(tenant) ].join("\t")
  puts [ index, "held_before_events", *SignInLinkCount.counts(tenant, match: nil) ].join("\t")
end
