# frozen_string_literal: true

require "test_helper"

# A Person Development write that loses to another on the same stream is
# refused with a message the person can act on (#651), never a 500 or an
# MCP internal error.
class Operations::Assessments::VersionConflictTest < ActiveSupport::TestCase
  # Once the aggregate has loaded, another writer appends to its stream, so
  # the comment's store meets a real version conflict.
  module LandWriteBeforeComment
    def post_comment(...)
      if (stream = Thread.current[:land_write_before_comment])
        Thread.current[:land_write_before_comment] = nil
        Rails.configuration.event_store.publish(RubyEventStore::Event.new(metadata: { tenant_id: ActsAsTenant.current_tenant.id }),
                                                stream_name: stream, expected_version: :auto)
      end
      super
    end
  end
  PersonDevelopment::Aggregate.prepend(LandWriteBeforeComment)

  setup do
    @tenant = create(:tenant)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @person, role: :member)
      @framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: @framework_id, name: "Eng")
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Eng")
      @role = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      create(:framework_level, role_id: @role.role_id, ordinal: 2, title: "Mid", code: "E2")
      cat = create(:framework_capability_category, framework_id: @framework_id, name: "Thinking", ordinal: 1)
      @cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: @cap.capability_id, role_id: @role.role_id, weight: 1.0)
      create(:framework_behavioural_expectation, capability_id: @cap.capability_id, level_ordinal: 2, description: "X")
      PersonDevelopment::CommandHandler.new.assign_to_framework(@person.id, @framework_id, @role.role_id,
        FrameworkState::Level.find_by(role_id: @role.role_id, ordinal: 2).level_id)
      @assignment = PersonFrameworkAssignment.for_person(@person.id).first
    end
    @context = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @person)
    Thread.current[:land_write_before_comment] = EventStreamNaming.person_development_stream(@person.id, @framework_id, tenant: @tenant)
  end

  teardown { Thread.current[:land_write_before_comment] = nil }

  def comment_params
    { assignment_id: @assignment.id, capability_stable_id: @cap.stable_id, level_ordinal: 2, body: "Nice work" }
  end

  should "refuse the write as a conflict and store nothing" do
    error = assert_raises(Operations::Base::ConflictError) do
      ActsAsTenant.with_tenant(@tenant) { Operations::Assessments::PostComment.call(context: @context, params: comment_params) }
    end

    assert_equal PersonDevelopment::Repository::VERSION_CONFLICT, error.message
    assert_equal 0, ActsAsTenant.with_tenant(@tenant) { PersonDevelopmentComment.count }
  end

  should "answer over MCP with invalid params and the same message" do
    payload = { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
                "params" => { "name" => "assessments_post_comment", "arguments" => comment_params.transform_keys(&:to_s) } }
    response = ActsAsTenant.with_tenant(@tenant) do
      Mcp::RequestHandler.new(context: @context, scopes: [ "read", "write" ]).call(payload)
    end

    assert_equal(-32602, response.dig(:error, :code))
    assert_equal PersonDevelopment::Repository::VERSION_CONFLICT, response.dig(:error, :message)
  end
end
