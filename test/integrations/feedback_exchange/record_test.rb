# frozen_string_literal: true

require "test_helper"

class FeedbackExchange::RecordTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @author = create(:person, tenant: @tenant, email: "a@example.com")
    @recipient = create(:person, tenant: @tenant, email: "r@example.com")
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "skip an item whose author cannot be named, and keep the others" do
    orphan = build(:evidence_item, tenant: @tenant, author_id: SecureRandom.uuid_v7, person_id: @recipient.id)
    named = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id)

    records = FeedbackExchange::Record.for([ orphan, named ])

    assert_equal [ named.id ], records.pluck(:id)
  end

  should "name the exchange origin on an item that was itself imported" do
    item = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id, recorded_via: "feedback_exchange")
    item.update_column(:external_reference, { system: "lattice", external_id: "l-9" })

    record = FeedbackExchange::Record.for([ item.reload ]).sole

    assert_equal({ system: "lattice", id: "l-9" }, record[:external_reference])
  end

  should "leave external_reference null for an ordinary link such as a pull request" do
    item = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id,
                                  external_reference: { system: "github", url: "https://github.com/o/r/pull/1" })

    assert_nil FeedbackExchange::Record.for([ item ]).sole[:external_reference]
  end

  should "skip an item whose person has no email" do
    ActsAsTenant.with_tenant(@tenant) { @author.update_column(:email, "") }
    item = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id)

    assert_empty FeedbackExchange::Record.for([ item ])
  end

  should "link feedback a publish stranded to the hub, not to the retired cell" do
    placed = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id)
    stranded = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id,
                                      framework_id: placed.framework_id)
    stranded.evidence_links.update_all(link_status: "removed", removed_at: Time.current,
                                       removal_reason: "framework_migration_archived")
    create(:person_framework_assignment, tenant: @tenant, person_id: @recipient.id, framework_id: placed.framework_id)

    urls = FeedbackExchange::Record.for([ placed, stranded ]).to_h { |record| [ record[:id], record[:source_url] ] }

    assert_includes urls[placed.id], "capability=#{placed.capability_stable_id}"
    assert_includes urls[stranded.id], "##{EvidenceItem.dom_id(stranded.id)}"
    assert_not_includes urls[stranded.id], "capability="
  end

  should "leave source_url null rather than fail when the app has no host" do
    item = create(:evidence_item, tenant: @tenant, author: @author, person_id: @recipient.id)
    options = Rails.application.config.action_mailer.default_url_options

    Rails.application.config.action_mailer.stub(:default_url_options, options.except(:host)) do
      assert_nil FeedbackExchange::Record.for([ item ]).sole[:source_url]
    end
  end
end
