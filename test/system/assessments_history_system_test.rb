# frozen_string_literal: true

require "application_system_test_case"

class AssessmentsHistorySystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant)
    @user = FactoryBot.create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @person = FactoryBot.create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @user, person: @person)

      handler = Frameworks::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      handler.create_framework(@framework_id, "Test Framework")
      rf_id = SecureRandom.uuid_v7
      role_id = SecureRandom.uuid_v7
      level_id = SecureRandom.uuid_v7
      handler.add_role_family(@framework_id, rf_id, "Engineering")
      handler.add_role(@framework_id, role_id, rf_id, "Software Engineer", "E", "ic")
      handler.add_level(@framework_id, level_id, role_id, 1, "Engineer 1", "E1", is_entry: true)
      handler.add_level(@framework_id, SecureRandom.uuid_v7, role_id, 2, "Engineer 2", "E2")

      # The chip bar marks a category once its section reaches the header, so
      # the category the test ends in needs a page below it long enough to get
      # there, as a real assessment has.
      @stable_ids = {}
      @categories = { "Thinking" => 1, "Delivering" => 1, "Leading" => 6 }.each_with_index.map do |(name, count), index|
        cat_id = SecureRandom.uuid_v7
        handler.add_capability_category(@framework_id, cat_id, name, ordinal: index + 1)
        @stable_ids[cat_id] = Array.new(count) do |n|
          cap_id = SecureRandom.uuid_v7
          stable_id = SecureRandom.uuid_v7
          handler.add_capability(@framework_id, cap_id, stable_id, cat_id, "#{name} capability #{n + 1}")
          handler.create_capability_role_binding(@framework_id, SecureRandom.uuid_v7, cap_id, role_id, weight: 1.0)
          [ 1, 2 ].each do |ordinal|
            handler.set_behavioural_expectation(@framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7, cap_id, ordinal,
                                                "#{name} expectation #{n + 1} at level #{ordinal}")
          end
          stable_id
        end
        cat_id
      end
      @target_category = @categories.second
      @target_stable_id = @stable_ids[@target_category].first
      handler.publish_version(@framework_id, "test")

      PersonDevelopment::CommandHandler.new.assign_to_framework(@person.id, @framework_id, role_id, level_id)
      cycle_id = SecureRandom.uuid_v7
      cycles = AssessmentCycles::CommandHandler.new
      cycles.define_cycle(cycle_id, @framework_id, "Q1", "regular", 1, defined_by: @person.id)
      cycles.enroll(cycle_id, @person.id, enrolled_by: @person.id)
      @assignment = PersonFrameworkAssignment.for_person(@person.id).first
    end

    sign_in_as(@user)
  end

  [ [ "desktop", DESKTOP_SIZE ], [ "phone", MOBILE_SIZE ] ].each do |label, size|
    context "on a #{label}" do
      setup { resize_page_to(*size) }

      should "add one history entry when the assessment opens, and show it again on Back from the next page" do
        open_assessment_by_link

        execute_script("document.querySelector('a[href=\"#{assessments_path}\"]').click()")
        assert_current_path assessments_path
        assert_text "My Assessments"

        page.go_back
        assert_current_path assessment_path(@assignment)
        await_matrix
        assert_selector "section#category-#{@categories.first}"

        page.go_back
        assert_current_path assessments_path
        assert_text "My Assessments"
      end

      should "leave the assessment in one Back after clicks inside it, and return to the same place on Forward" do
        open_assessment_by_link
        click_inside_assessment
        url_inside = current_url

        page.go_back
        assert_current_path assessments_path
        assert_text "My Assessments"

        page.go_forward
        assert_equal url_inside, current_url
        await_matrix
        assert_current_category @target_category
        assert_level_chosen @target_stable_id, 2
      end

      should "keep the category in the URL when the matrix reloads itself" do
        open_assessment_by_link
        click_inside_assessment
        assert_includes current_url, "category=#{@target_category}"

        execute_script(<<~JS)
          const frame = document.querySelector("turbo-frame#assessment-matrix")
          frame.firstElementChild.dataset.stale = "true"
          frame.reload()
        JS
        assert_no_selector "turbo-frame#assessment-matrix [data-stale]", visible: :all
        await_matrix

        assert_includes current_url, "category=#{@target_category}"
      end

      should "open on the same category, card and level after a reload" do
        open_assessment_by_link
        click_inside_assessment
        url_inside = current_url
        assert_includes url_inside, "category=#{@target_category}"
        assert_includes url_inside, "capability=#{@target_stable_id}"
        assert_includes url_inside, "level_ordinal=2"

        visit url_inside
        await_matrix
        assert_current_category @target_category
        assert_selector "section#category-#{@target_category} [data-matrix-target='card'][data-focused='true']"
        assert_level_chosen @target_stable_id, 2
      end
    end
  end

  private

  # A Turbo visit, not `visit`: Back then relies on Turbo restoring the page
  # from the history entry's state, which a full load would hide.
  def open_assessment_by_link
    visit assessments_path
    assert_text "My Assessments"
    execute_script("document.querySelector('a[href=\"#{assessment_path(@assignment)}\"]').click()")
    assert_current_path assessment_path(@assignment)
    await_matrix
  end

  def await_matrix
    assert_selector "turbo-frame#assessment-matrix[complete]", visible: :all
    wait_for_stimulus "matrix"
    wait_for_stimulus "category-nav"
  end

  def click_inside_assessment
    @categories.first(2).each do |category|
      execute_script("document.querySelector('nav#category-tabs [data-category-id=\"#{category}\"]').click()")
      assert_current_category category
      execute_script("document.querySelector('section#category-#{category} [data-action=\"click->matrix#focusCapability\"]').click()")
      assert_selector "section#category-#{category} [data-matrix-target='card'][data-focused='true']"
    end
    execute_script("document.querySelector('#{level_chip(@target_stable_id, 2)}').click()")
    assert_level_chosen @target_stable_id, 2
  end

  def level_chip(stable_id, ordinal)
    "button[data-capability-stable-id=\"#{stable_id}\"][data-level-ordinal=\"#{ordinal}\"]"
  end

  def assert_level_chosen(stable_id, ordinal)
    assert_selector "#{level_chip(stable_id, ordinal)}[aria-pressed='true']", visible: :all
  end

  def assert_current_category(category)
    assert_selector "nav#category-tabs a[data-category-id='#{category}'][aria-current='page']", visible: :all
  end
end
