# frozen_string_literal: true

require "test_helper"
require "rake"

# org_graph:forgetting:forget names a refusal by its class, its message while LOG_ERROR_MESSAGES is on, and where it
# was raised.
class OrgGraphForgettingTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["org_graph:forgetting:forget"].reenable
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant)
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
    end
  end

  def forget
    assert_raises(SystemExit) do
      capture_io { Rake::Task["org_graph:forgetting:forget"].invoke(@tenant.id, @person.id, @admin.id) }
    end
  end

  test "a refusal names the person, the class and where it was raised, without its message while LOG_ERROR_MESSAGES is off" do
    error = with_log_error_messages(false) { forget }

    assert_not error.success?
    assert_match(%r{\A\[#{@tenant.id}\] #{@person.id} refused: OrgGraph::Forgetting::Refused at app/contexts/org_graph/forgetting\.rb:\d+\z},
                 error.message)
  end

  test "a refusal says why while LOG_ERROR_MESSAGES is on" do
    error = with_log_error_messages(true) { forget }

    assert_match(%r{\A\[#{@tenant.id}\] #{@person.id} refused: OrgGraph::Forgetting::Refused: .+ at app/contexts/org_graph/forgetting\.rb:\d+\z},
                 error.message)
  end
end
