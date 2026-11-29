# frozen_string_literal: true

require "application_system_test_case"

# End to end over the real cable: the page subscribes with its signed name, the
# channel checks the viewer's rights, and a broadcast reaches the page.
class LiveStreamsSystemTest < ApplicationSystemTestCase
  setup do
    page.driver.browser.manage.window.resize_to(1400, 1000)
    @tenant = FactoryBot.create(:tenant)
    @user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      @person = FactoryBot.create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @user, person: @person)
    end
    sign_in_as(@user)
  end

  should "signal the assessment page when its stream changes" do
    assignment = assign_to_framework
    visit assessment_path(assignment)
    assert_connected Live::AssessmentChannel
    page.execute_script('document.getElementById("assessment-sync-signal").dataset.probe = "before"')

    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.record_evidence(@person.id, @framework_id, SecureRandom.uuid_v7,
        capability_stable_id: @cap_stable, level_ordinal: 1, source: "self",
        evidence_type: "project_outcome", title: "Shipped the thing", content: "Body.",
        author_id: @person.id, valence: "demonstrated")
    end

    assert_selector "#assessment-sync-signal", visible: :all
    assert_no_selector "#assessment-sync-signal[data-probe]", visible: :all
  end

  private

  def assert_connected(channel)
    assert_selector "turbo-cable-stream-source[channel='#{channel.name}'][connected]", visible: :all
  end

  def assign_to_framework
    ActsAsTenant.with_tenant(@tenant) do
      handler = Frameworks::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      handler.create_framework(@framework_id, "Test FW")
      rf_id = SecureRandom.uuid_v7
      role_id = SecureRandom.uuid_v7
      level_id = SecureRandom.uuid_v7
      cap_id = SecureRandom.uuid_v7
      cat_id = SecureRandom.uuid_v7
      @cap_stable = SecureRandom.uuid_v7
      handler.add_role_family(@framework_id, rf_id, "Engineering")
      handler.add_role(@framework_id, role_id, rf_id, "Engineer", "E", "ic")
      handler.add_level(@framework_id, level_id, role_id, 1, "Engineer 1", "E1", is_entry: true)
      handler.add_capability_category(@framework_id, cat_id, "Thinking", ordinal: 1)
      handler.add_capability(@framework_id, cap_id, @cap_stable, cat_id, "Critical Thinking")
      handler.create_capability_role_binding(@framework_id, SecureRandom.uuid_v7, cap_id, role_id, weight: 1.0)
      handler.set_behavioural_expectation(@framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7, cap_id, 1, "Synthesises")
      handler.publish_version(@framework_id, "test")
      PersonDevelopment::CommandHandler.new.assign_to_framework(@person.id, @framework_id, role_id, level_id)
      PersonFrameworkAssignment.for_person(@person.id).first
    end
  end
end
