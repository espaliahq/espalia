# frozen_string_literal: true

require "test_helper"
require_relative "../support/advisory_lock_spy"
require_relative "../support/rebuild_lock"

class TenantUserTest < ActiveSupport::TestCase
  include AdvisoryLockSpy
  include RebuildLock
  include ActiveJob::TestHelper
  setup do
    @tenant = create(:tenant)
    @user = create(:user)
  end

  subject { ActsAsTenant.with_tenant(@tenant) { build(:tenant_user, tenant: @tenant, user: @user) } }

  context "associations" do
    should belong_to(:tenant)
    should belong_to(:user).without_validating_presence
    should belong_to(:person).optional
  end

  context "validations" do
    should validate_presence_of(:role)

    should "need a user until forgotten" do
      membership = ActsAsTenant.with_tenant(@tenant) { build(:tenant_user, tenant: @tenant, user: nil) }

      assert_not membership.valid?
      membership.forgotten_at = Time.current
      assert membership.valid?
    end
  end

  context "a forgotten membership" do
    should "be out of reach of every tenant query" do
      ActsAsTenant.with_tenant(@tenant) do
        membership = create(:tenant_user, tenant: @tenant, user: @user)
        membership.update!(user: nil, forgotten_at: Time.current)

        assert_nil TenantUser.find_by(id: membership.id)
        assert_not_includes @tenant.users, @user
        assert_includes @tenant.tenant_users.map(&:id), membership.id
      end
    end
  end

  context "destroying a membership" do
    should "tell the admin left behind that they are the only one" do
      ada, bo = ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
        [ :admin, :admin ].map { create(:tenant_user, tenant: @tenant, role: it, person: create(:person, tenant: @tenant)) }
      end

      ActsAsTenant.with_tenant(@tenant) { bo.destroy! }

      assert_equal ada.user_id, ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.find_by!(kind: "one_admin").user_id }
    end
  end

  context ".admitted" do
    # LEAVER_ADDRESS asks only whether a leaver holds a login's address. It
    # can skip asking whether someone admitted holds it too because this index
    # makes that impossible. Drop or loosen the index and the rule must ask.
    should "rely on one person per address in a tenant, ignoring case" do
      index = ActiveRecord::Base.connection.indexes(:people).find { it.name == "index_people_on_tenant_id_and_lower_email" }

      assert index, "TenantUser.admitted depends on index_people_on_tenant_id_and_lower_email"
      assert index.unique, "TenantUser.admitted depends on that index being unique"
      assert_equal "tenant_id, lower((email)::text)", index.columns
      assert_nil index.where, "TenantUser.admitted depends on that index covering every person"
    end

    # PersonlessMemberships#end_refused! asks the same question of an address
    # the login has already left, so the two must agree on every person.
    should "judge each person as PersonlessMemberships::LEAVER_AT does for the login's address" do
      other = create(:tenant)
      people = {
        "a leaver" => [ true, @tenant, { status: "inactive" } ],
        "a leaver in another case" => [ true, @tenant, { status: "inactive", email: "PAT@EXAMPLE.COM" } ],
        "someone admitted" => [ false, @tenant, { status: "active" } ],
        "a leaver in another tenant" => [ false, other, { status: "inactive" } ],
        "a leaver at another address" => [ false, @tenant, { status: "inactive", email: "someone@example.com" } ]
      }
      leaver_at = PersonlessMemberships.const_get(:LEAVER_AT)

      people.each do |name, (refused, tenant, attributes)|
        TenantUser.transaction do
          login = create(:user, email: "pat@example.com")
          membership = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: login, person: nil) }
          ActsAsTenant.with_tenant(tenant) { create(:person, tenant:, **{ email: "pat@example.com" }.merge(attributes)) }
          scope = TenantUser.unscoped.where(id: membership.id)

          assert_equal [ refused, refused ], [ scope.where(TenantUser::LEAVER_ADDRESS).exists?, scope.where(leaver_at, login.email).exists? ], name
          raise ActiveRecord::Rollback
        end
      end
    end
  end

  context "role enum" do
    should "default to member" do
      ActsAsTenant.with_tenant(@tenant) do
        tenant_user = create(:tenant_user, tenant: @tenant, user: @user)
        assert tenant_user.member?
      end
    end

    should "accept admin role" do
      ActsAsTenant.with_tenant(@tenant) do
        tenant_user = build(:tenant_user, tenant: @tenant, user: @user, role: :admin)
        assert tenant_user.valid?
        assert tenant_user.admin?
      end
    end
  end

  context "uniqueness" do
    should "prevent duplicate user within a tenant" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: @user)
        duplicate = build(:tenant_user, tenant: @tenant, user: @user)
        assert_not duplicate.valid?
      end
    end

    should "allow same user in different tenants" do
      other_tenant = create(:tenant)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user) }
      ActsAsTenant.with_tenant(other_tenant) do
        other_membership = build(:tenant_user, tenant: other_tenant, user: @user)
        assert other_membership.valid?
      end
    end
  end

  context "#ensure_person!" do
    setup do
      @tenant_user = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user, person: nil) }
    end

    should "start no stream while the HRIS sync writes the tenant's people" do
      person = @tenant_user.ensure_person!

      assert_empty person_stream(person)
    end

    should "share the structure's lock first, and leave the tenant's row alone" do
      @tenant.update!(org_graph_people_projected_at: Time.current)

      taken = locks_taken { @tenant_user.ensure_person! }

      structure = ActsAsTenant.with_tenant(@tenant) { EventStreamNaming.org_structure_stream }
      assert_equal [ structure, true ], taken.first
      assert_empty taken.select { |name, _| name == :tenant_row }
    end

    should "record a new person for a tenant loaded before the cut-over" do
      @tenant.update!(org_graph_people_projected_at: Time.current)
      @tenant_user.tenant.org_graph_people_projected_at = nil

      assert_kind_of OrgGraph::Events::PersonRecorded, person_stream(@tenant_user.ensure_person!).sole
    end

    should "record a new person as Espalia's once the tenant is cut over to the Org Graph" do
      @tenant.update!(org_graph_people_projected_at: Time.current)

      recorded = person_stream(@tenant_user.ensure_person!).sole

      assert_kind_of OrgGraph::Events::PersonRecorded, recorded
      assert_equal [ "espalia", "employed" ], recorded.data.values_at(:provider, :employment_status)
    end

    should "let a first sign-in during a history rebuild through, then record the person once after it" do
      @tenant.update!(org_graph_people_projected_at: Time.current)

      person = while_rebuilding(@tenant, OrgGraph::Projections::History) do
        @tenant_user.ensure_person!.tap { assert_empty person_stream(it) }
      end

      assert_equal person.id, @tenant_user.reload.person_id
      assert_enqueued_jobs 1, only: OrgGraph::RecordSignedInPersonJob
      2.times { perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob) { OrgGraph::RecordSignedInPersonJob.perform_later(@tenant, person.id) } }
      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob)

      assert_kind_of OrgGraph::Events::PersonRecorded, person_stream(person).sole
    end

    should "queue no retry for a first sign-in during a history rebuild that rolls back" do
      @tenant.update!(org_graph_people_projected_at: Time.current)

      @tenant_user.stub(:link_to!, ->(*, **) { raise "the link failed" }) do
        while_rebuilding(@tenant, OrgGraph::Projections::History) do
          assert_raises(RuntimeError) { @tenant_user.ensure_person! }
        end
      end

      assert_no_enqueued_jobs only: OrgGraph::RecordSignedInPersonJob
    end

    [ SolidQueue::Job::EnqueueError, ActiveJob::EnqueueError ].each do |failure|
      should "let a first sign-in during a history rebuild through, reporting a retry it can't queue (#{failure})" do
        @tenant.update!(org_graph_people_projected_at: Time.current)

        person = nil
        assert_error_reported(failure) do
          OrgGraph::RecordSignedInPersonJob.queue_adapter.stub(:enqueue, ->(*) { raise failure, "queue down" }) do
            person = while_rebuilding(@tenant, OrgGraph::Projections::History) { @tenant_user.ensure_person! }
          end
        end

        assert_equal person.id, @tenant_user.reload.person_id
      end
    end

    context "for an existing person in a cut-over tenant" do
      setup do
        @tenant.update!(org_graph_people_projected_at: Time.current)
        @existing = ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .claim_facts(OrgGraph::StructureAggregate::HRIS_FACTS, "hibob", effective_on: "2026-11-01")
          create(:person, tenant: @tenant, email: @user.email, job_title: "Analyst", external_id: "bob-1", hris_source: "hibob")
        end
      end

      should "record one with no stream from their row, as their HRIS's" do
        assert_equal @existing, @tenant_user.ensure_person!

        assert_equal [ "hibob", "Analyst" ], person_stream(@existing).sole.data.values_at(:provider, :title)
      end

      should "leave one who already has a stream alone" do
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .record_person(@existing.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
        end

        @tenant_user.ensure_person!

        assert_equal 1, person_stream(@existing).size
      end

      should "keep the link and report it when recording fails" do
        failing = Object.new
        def failing.record_person(*, **) = raise("HiBob supplies title; change it there")
        reported = []

        Rails.error.stub(:report, ->(error, **) { reported << error.message unless error.is_a?(HrisSyncIssue::NoAdmin) }) do
          OrgGraph::CommandHandler.stub(:new, failing) { assert_equal @existing, @tenant_user.ensure_person! }
        end

        assert_equal @existing.id, @tenant_user.reload.person_id
        assert_equal [ "HiBob supplies title; change it there" ], reported
        assert_empty person_stream(@existing)
      end

      should "keep the link when looking up their stream fails in the database" do
        broken = SimpleDelegator.new(Rails.configuration.event_store)
        def broken.read
          return super if @failed

          @failed = true
          ActiveRecord::Base.connection.execute("SELECT no_such_column FROM people")
        end

        Rails.error.stub(:report, ->(*, **) { }) do
          Rails.configuration.stub(:event_store, broken) { assert_equal @existing, @tenant_user.ensure_person! }
        end

        assert_equal @existing.id, @tenant_user.reload.person_id
      end
    end
  end

  private

  def person_stream(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: @tenant)).to_a
  end
end
