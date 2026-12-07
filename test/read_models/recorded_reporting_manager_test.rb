# frozen_string_literal: true

require "test_helper"
require_relative "../support/recorded_manager_helpers"

class RecordedReportingManagerTest < ActiveSupport::TestCase
  include RecordedManagerHelpers

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @framework_id = SecureRandom.uuid_v7
    @hris_manager = create(:person, tenant: @tenant, name: "Hana")
    @recorded = create(:person, tenant: @tenant, name: "Rui")
    @kept = create(:person, tenant: @tenant, name: "Kim", manager: @hris_manager)
    @none = create(:person, tenant: @tenant, name: "Noa", manager: @hris_manager)
    @never = create(:person, tenant: @tenant, name: "Eli", manager: @hris_manager)
    record_manager(@kept, @framework_id, @recorded)
    record_manager(@none, @framework_id, nil)
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context ".effective_manager_id_for" do
    should "answer the recorded manager over the row" do
      assert_equal @recorded.id, RecordedReportingManager.effective_manager_id_for(@kept.id, @framework_id)
    end

    should "answer nobody once the stream records no manager, whoever the row names" do
      assert_nil RecordedReportingManager.effective_manager_id_for(@none.id, @framework_id)
    end

    should "answer the row's manager while the stream has never recorded one" do
      assert_equal @hris_manager.id, RecordedReportingManager.effective_manager_id_for(@never.id, @framework_id)
    end

    should "answer from the stream while a rebuild has dropped the rows" do
      RecordedReportingManager.delete_all

      assert_equal @recorded.id, RecordedReportingManager.effective_manager_id_for(@kept.id, @framework_id)
      assert_nil RecordedReportingManager.effective_manager_id_for(@none.id, @framework_id)
    end

    should "answer the latest record once a manager is recorded again" do
      record_manager(@none, @framework_id, @recorded)
      RecordedReportingManager.delete_all

      assert_equal @recorded.id, RecordedReportingManager.effective_manager_id_for(@none.id, @framework_id)
    end

    should "read another framework's stream on its own" do
      assert_equal @hris_manager.id, RecordedReportingManager.effective_manager_id_for(@none.id, SecureRandom.uuid_v7)
    end
  end

  context ".effective_manager_ids_for" do
    should "answer every person given" do
      ids = RecordedReportingManager.effective_manager_ids_for([ @kept.id, @none.id, @never.id ], @framework_id)

      assert_equal({ @kept.id => @recorded.id, @none.id => nil, @never.id => @hris_manager.id }, ids)
    end

    should "take three queries however many people it is asked about" do
      many = create_list(:person, 5, tenant: @tenant, manager: @hris_manager).map(&:id)

      assert_queries_count(3) do
        RecordedReportingManager.effective_manager_ids_for([ @kept.id, @none.id, @never.id, *many ], @framework_id)
      end
    end
  end

  context ".recorded_manager_ids_for" do
    should "refuse to look anyone up without a tenant, even when every row is there" do
      ActsAsTenant.current_tenant = nil

      assert_raises(ArgumentError) { RecordedReportingManager.recorded_manager_ids_for([ @kept.id ], @framework_id) }
    end
  end
end
