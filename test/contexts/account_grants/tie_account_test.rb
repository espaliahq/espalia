# frozen_string_literal: true

require "test_helper"

# The grants stream ties a membership with no person to the person whose
# address its login moved off, and never replaces a tie.
class AccountGrants::TieAccountTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    as_tenant do
      @ada = create(:person, tenant: @tenant)
      @bo = create(:person, tenant: @tenant)
      @account = create(:tenant_user, tenant: @tenant, person: nil)
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def with_grants(&) = as_tenant { AccountGrants::Repository.new.with_grants(&) }

  def tie(person, account = @account)
    with_grants { it.tie_account(tenant_user_id: account.id, person_id: person.id, effective_on: @tenant.today) }
  end

  def link(person, match, **)
    with_grants { it.link_account(tenant_user_id: @account.id, person_id: person.id, effective_on: @tenant.today, match:, **) }
  end

  def tie_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant))
      .of_type(AccountGrants::Events::AccountTiedToPerson).to_a
  end

  should "tie the membership, with the day and the reason" do
    tie(@ada)

    assert_equal({ tenant_user_id: @account.id, person_id: @ada.id, effective_on: @tenant.today.iso8601, reason: "address_moved" },
      tie_events.sole.data)
    assert_equal({ @account.id => @ada.id }, as_tenant { AccountGrants::Repository.new.load_grants.ties })
    assert_equal @ada.id, @account.reload.tied_person_id
  end

  should "keep a tie it already holds, to anyone" do
    tie(@ada)
    tie(@bo)
    tie(@ada)

    assert_equal [ @ada.id ], tie_events.map { it.data[:person_id] }
  end

  should "keep a tie an unlink made" do
    as_tenant { @account.link_to!(@bo, match: :admin) }
    with_grants { it.unlink_account(tenant_user_id: @account.id, effective_on: @tenant.today, reason: :cleared) }

    tie(@ada)

    assert_empty tie_events
    assert_equal @bo.id, @account.reload.tied_person_id
  end

  should "tie nothing the stream links to a person" do
    as_tenant { @account.link_to!(@bo, match: :admin) }

    tie(@ada)

    assert_empty tie_events
  end

  should "refuse an unknown reason" do
    assert_raises(ArgumentError) do
      with_grants { it.tie_account(tenant_user_id: @account.id, person_id: @ada.id, effective_on: @tenant.today, reason: "other") }
    end
  end

  context "a link to someone else while the tied person is here" do
    setup { tie(@ada) }

    should "be refused unless an admin makes it" do
      %w[sign_in hris_email provisioned].each do |match|
        assert_raises(AccountGrants::Aggregate::TiedElsewhere, match) { link(@bo, match) }
      end
      assert_nil @account.reload.person_id
    end

    should "go ahead when an admin makes it" do
      link(@bo, "admin")

      assert_equal @bo.id, @account.reload.person_id
    end

    should "go ahead to the tied person" do
      link(@ada, "provisioned")

      assert_equal @ada.id, @account.reload.person_id
    end

    should "go ahead once the tied person is no longer admitted" do
      link(@bo, "provisioned", tie_released: true)

      assert_equal @bo.id, @account.reload.person_id
    end

    should "be refused through the command handler while the tied person is admitted" do
      assert_raises(AccountGrants::Aggregate::TiedElsewhere) do
        as_tenant { @account.link_to!(@bo, match: :provisioned) }
      end
    end

    should "go ahead through the command handler once the tied person has left" do
      @ada.update_columns(status: "inactive")

      as_tenant { @account.link_to!(@bo, match: :provisioned) }

      assert_equal @bo.id, @account.reload.person_id
    end
  end
end
