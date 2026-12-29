# frozen_string_literal: true

require "test_helper"

# A Person Development write that loses to another on the same stream shows
# the person a message asking them to try again, never a 500 (#651).
class VersionConflictTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  # Once the aggregate has loaded, another writer appends to its stream, so
  # the comment's store meets a real version conflict.
  module LandWriteBeforeComment
    def post_comment(...)
      if (stream = Thread.current[:land_write_before_web_comment])
        Thread.current[:land_write_before_web_comment] = nil
        Rails.configuration.event_store.publish(RubyEventStore::Event.new(metadata: { tenant_id: ActsAsTenant.current_tenant.id }),
                                                stream_name: stream, expected_version: :auto)
      end
      super
    end
  end
  PersonDevelopment::Aggregate.prepend(LandWriteBeforeComment)

  class ProbeController < ApplicationController
    def create
      authorize :home, :show?
      raise Operations::Base::ConflictError, PersonDevelopment::Repository::VERSION_CONFLICT
    end
  end

  setup do
    @tenant = create(:tenant)
    @user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: @user.email, name: "Dev")
      create(:tenant_user, tenant: @tenant, user: @user, person: @person)
      framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: framework_id, name: "Engineering Growth")
      rf = create(:framework_role_family, framework_id: framework_id, name: "Engineering")
      role = create(:framework_role, role_family_id: rf.role_family_id, name: "Software Engineer", code: "E", track: "ic")
      level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
      cat = create(:framework_capability_category, framework_id: framework_id, name: "Thinking", ordinal: 1)
      @cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: @cap.capability_id, role_id: role.role_id, weight: 1.0)
      create(:framework_behavioural_expectation, capability_id: @cap.capability_id, level_ordinal: 2, description: "Synthesises")
      PersonDevelopment::CommandHandler.new.assign_to_framework(@person.id, framework_id, role.role_id, level.level_id)
      @assignment = PersonFrameworkAssignment.for_person(@person.id).first
      @stream = EventStreamNaming.person_development_stream(@person.id, framework_id, tenant: @tenant)
    end
    sign_in @user
  end

  teardown { Thread.current[:land_write_before_web_comment] = nil }

  should "send a comment that lost the race back with the message, storing nothing" do
    Thread.current[:land_write_before_web_comment] = @stream
    post assessment_comments_path(@assignment), params: {
      comment: { capability_stable_id: @cap.stable_id, level_ordinal: 2, body: "Working on it." }
    }

    assert_response :redirect
    assert_includes flash[:alert], PersonDevelopment::Repository::VERSION_CONFLICT
    assert_equal 0, ActsAsTenant.with_tenant(@tenant) { PersonDevelopmentComment.count }
  end

  def with_probe(&)
    with_routing do |set|
      set.draw do
        devise_for :users
        post "/probe", to: "version_conflict_test/probe#create"
        root to: "home#show"
      end
      yield
    end
  end

  context "a conflict no action rescues" do
    should "answer JSON with 409 and the message" do
      with_probe do
        post "/probe", as: :json

        assert_response :conflict
        assert_equal PersonDevelopment::Repository::VERSION_CONFLICT, response.parsed_body["error"]
      end
    end

    should "send a page back with the message as its alert" do
      with_probe do
        post "/probe", headers: { "HTTP_REFERER" => "http://www.example.com/somewhere" }

        assert_redirected_to "http://www.example.com/somewhere"
        assert_equal PersonDevelopment::Repository::VERSION_CONFLICT, flash[:alert]
      end
    end
  end
end
