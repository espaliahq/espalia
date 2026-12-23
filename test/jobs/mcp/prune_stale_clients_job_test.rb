# frozen_string_literal: true

require "test_helper"

class Mcp::PruneStaleClientsJobTest < ActiveSupport::TestCase
  include McpRequestCredentialsHelpers

  setup do
    @user   = create(:user)
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user) }
  end

  # Factory shorthand — we want to control dynamically_registered_at
  # and the latest token's created_at independently of Time.current.
  def dcr_app(name:, registered_at:, last_token_at: nil)
    app = Mcp::Application.create!(
      name: name, redirect_uri: "http://localhost:7777/cb",
      scopes: "read", confidential: false,
      dynamically_registered_at: registered_at
    )
    if last_token_at
      Mcp::AccessToken.create!(
        application: app, resource_owner_id: @user.id, tenant_id: @tenant.id,
        scopes: "read", expires_in: 3600, created_at: last_token_at
      )
    end
    app
  end

  def pending_approval_for(app, expires_at: Time.current + Mcp::PendingApproval::EXPIRY_WINDOW)
    as_mcp_call_by(@user, app, tenant: @tenant) do
      Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: app,
        operation_class: "Operations::System::Whoami", arguments: {}, expires_at:
      )
    end
  end

  def manual_app(name:)
    Mcp::Application.create!(
      name: name, redirect_uri: "http://localhost:7777/cb",
      scopes: "read", confidential: false
      # dynamically_registered_at intentionally nil — admin-registered
    )
  end

  context "scope: dcr_stale" do
    should "select DCR apps whose latest token (or registration time) is past the cutoff" do
      stale_no_token  = dcr_app(name: "stale-no-token",  registered_at: 60.days.ago)
      stale_old_token = dcr_app(name: "stale-old-token", registered_at: 60.days.ago, last_token_at: 45.days.ago)
      fresh_token     = dcr_app(name: "recently-used",   registered_at: 60.days.ago, last_token_at: 1.day.ago)
      recently_registered = dcr_app(name: "newly-registered", registered_at: 2.days.ago)
      _manual         = manual_app(name: "admin-app")

      ids = Mcp::Application.dcr_stale.pluck(:id)

      assert_includes ids, stale_no_token.id
      assert_includes ids, stale_old_token.id
      refute_includes ids, fresh_token.id
      refute_includes ids, recently_registered.id
      # Admin apps must never be selected — dynamically_registered_at is nil.
      assert_equal 0, Mcp::Application.dcr_stale.where(dynamically_registered_at: nil).count
    end
  end

  context "#perform" do
    should "delete stale DCR apps and their dependent tokens/grants" do
      stale = dcr_app(name: "stale", registered_at: 60.days.ago, last_token_at: 45.days.ago)
      as_consent_by(@user) { Mcp::AccessGrant.create!(
        application: stale, resource_owner_id: @user.id, tenant_id: @tenant.id,
        token: "g1", expires_in: 60, redirect_uri: "http://localhost:7777/cb",
        scopes: "read", created_at: 45.days.ago
      ) }

      result = nil
      assert_difference -> { Mcp::Application.count }, -1 do
        assert_difference -> { Mcp::AccessToken.count }, -1 do
          assert_difference -> { Mcp::AccessGrant.count }, -1 do
            result = Mcp::PruneStaleClientsJob.new.perform
          end
        end
      end
      assert_equal 1, result[:deleted]
      refute Mcp::Application.exists?(stale.id)
    end

    should "delete a stale client with its tokens, grants and approvals" do
      stale = dcr_app(name: "stale", registered_at: 60.days.ago)
      travel_to(45.days.ago) { pending_approval_for(stale) }

      Mcp::PruneStaleClientsJob.new.perform

      refute Mcp::Application.exists?(stale.id)
      refute Mcp::AccessToken.exists?(application_id: stale.id)
      refute Mcp::AccessGrant.exists?(application_id: stale.id)
      refute Mcp::PendingApproval.exists?(client_application_id: stale.id)
    end

    should "keep a client whose only recent activity is an approval still waiting" do
      waiting = dcr_app(name: "waiting", registered_at: 60.days.ago)
      approval = travel_to(2.hours.ago) { pending_approval_for(waiting, expires_at: 1.day.from_now) }

      Mcp::PruneStaleClientsJob.new.perform(cutoff: 1.hour)

      assert Mcp::Application.exists?(waiting.id)
      assert Mcp::PendingApproval.exists?(approval.id)
    end

    should "clear every table that references oauth_applications" do
      connection = ActiveRecord::Base.connection
      referencing = connection.tables.flat_map { |table|
        connection.foreign_keys(table).select { |fk| fk.to_table == "oauth_applications" }.map { |fk| [ table, fk.column ] }
      }
      cleared = Mcp::PruneStaleClientsJob::DEPENDENTS.map { |model, column| [ model.table_name, column.to_s ] }

      assert_equal referencing.sort, cleared.sort,
        "Mcp::PruneStaleClientsJob::DEPENDENTS must list every foreign key to oauth_applications, or the job can't delete a client"
    end

    should "leave manual apps untouched even if no tokens exist" do
      admin = manual_app(name: "admin")
      Mcp::PruneStaleClientsJob.new.perform
      assert Mcp::Application.exists?(admin.id)
    end

    should "return {deleted: 0} when nothing is stale" do
      dcr_app(name: "fresh", registered_at: 1.day.ago)
      result = Mcp::PruneStaleClientsJob.new.perform
      assert_equal({ deleted: 0, failed: 0 }, result)
    end

    should "prune the other batches, then fail the run, when one batch fails" do
      first, failing, last = %w[first failing last].map { dcr_app(name: it, registered_at: 60.days.ago) }
      job = Mcp::PruneStaleClientsJob.new
      prune = job.method(:prune_batch)

      job.stub(:prune_batch, ->(ids, threshold) {
        raise ActiveRecord::StatementInvalid, "batch failed" if ids == [ failing.id ]
        prune.call(ids, threshold)
      }) do
        assert_error_reported(ActiveRecord::StatementInvalid) do
          error = assert_raises(Mcp::PruneStaleClientsJob::BatchesFailed) { job.perform(batch_size: 1) }
          assert_equal "1 prune batch(es) failed", error.message
        end
      end

      refute Mcp::Application.exists?(first.id)
      assert Mcp::Application.exists?(failing.id)
      refute Mcp::Application.exists?(last.id)
    end

    should "keep a client that becomes active after the run selects it" do
      stale = dcr_app(name: "stale", registered_at: 60.days.ago)
      woken = dcr_app(name: "woken", registered_at: 60.days.ago)
      job = Mcp::PruneStaleClientsJob.new
      select = job.method(:candidate_ids)
      token = nil
      result = nil

      job.stub(:candidate_ids, ->(threshold) {
        select.call(threshold).tap {
          token = Mcp::AccessToken.create!(
            application: woken, resource_owner_id: @user.id, tenant_id: @tenant.id,
            scopes: "read", expires_in: 3600
          )
        }
      }) do
        result = job.perform
      end

      assert_equal({ deleted: 1, failed: 0 }, result)
      refute Mcp::Application.exists?(stale.id)
      assert Mcp::Application.exists?(woken.id)
      assert Mcp::AccessToken.exists?(token.id)
    end

    should "accept a Duration override for the cutoff (ops/testing)" do
      app = dcr_app(name: "10-day-old", registered_at: 10.days.ago)
      # Default 30-day window: untouched.
      Mcp::PruneStaleClientsJob.new.perform
      assert Mcp::Application.exists?(app.id)
      # 7-day window: removed.
      Mcp::PruneStaleClientsJob.new.perform(cutoff: 7.days)
      refute Mcp::Application.exists?(app.id)
    end
  end
end
