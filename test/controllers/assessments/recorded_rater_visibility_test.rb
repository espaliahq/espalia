# frozen_string_literal: true

require "test_helper"

# The recorded reporting manager outside the live line reads the assessment
# as a line manager does, and no more.
class Assessments::RecordedRaterVisibilityTest < ActionDispatch::IntegrationTest
  REPORT_TITLE = "Payments revamp"
  LINE_TITLE = "Incident review lead"
  WITHDRAWN_TITLE = "Abandoned spike"
  DISMISSAL_REASON = "Belongs under delivery instead"
  ACCEPT_STREAM = { "Accept" => "text/vnd.turbo-stream.html" }.freeze

  setup do
    @tenant = create(:tenant)
    @line_user = create(:user, password: "password123")
    @rater_user = create(:user, password: "password123")
    @report_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @line = create(:person, tenant: @tenant, email: @line_user.email, name: "Line Manager")
      create(:tenant_user, tenant: @tenant, user: @line_user, person: @line)
      @rater = create(:person, tenant: @tenant, email: @rater_user.email, name: "Recorded Rater")
      create(:tenant_user, tenant: @tenant, user: @rater_user, person: @rater)
      @report = create(:person, tenant: @tenant, email: @report_user.email, name: "Report", manager: @line)
      create(:tenant_user, tenant: @tenant, user: @report_user, person: @report)

      @framework_id, @role, @level, @category, @cap = build_framework("Eng Growth")
      @handler = PersonDevelopment::CommandHandler.new
      @handler.assign_to_framework(@report.id, @framework_id, @role.role_id, @level.level_id)
      @assignment = PersonFrameworkAssignment.find_by!(person_id: @report.id, framework_id: @framework_id)

      @cycle_id = SecureRandom.uuid_v7
      cycles = AssessmentCycles::CommandHandler.new
      cycles.define_cycle(@cycle_id, @framework_id, "H2", "regular", 1, defined_by: @line.id)
      cycles.enroll(@cycle_id, @report.id, enrolled_by: @line.id)

      create(:recorded_reporting_manager, tenant: @tenant, person_id: @report.id,
        framework_id: @framework_id, manager_id: @rater.id)

      @report_item = record(@report, @framework_id, @cap, REPORT_TITLE)
      @line_item = record(@line, @framework_id, @cap, LINE_TITLE)
      @withdrawn_item = record(@report, @framework_id, @cap, WITHDRAWN_TITLE)
      @handler.withdraw_evidence(@report.id, @framework_id, @withdrawn_item, withdrawn_by_id: @report.id)
    end
  end

  teardown { ActsAsTenant.current_tenant = nil }

  context "the assessment page" do
    should "show the recorded manager the activity entries and matrix evidence a line manager sees" do
      line_entries, line_cards = page_as(@line_user)
      rater_entries, rater_cards = page_as(@rater_user)

      assert_equal titles_for(@report_item, @line_item), line_cards.values.sort
      assert_equal line_cards, rater_cards
      assert_equal line_entries, rater_entries
      assert_includes rater_entries, "evidence_recorded activity-entry-evidence_recorded-#{@report_item}"
    end
  end

  context "the activity frame" do
    should "show the recorded manager the entries a line manager sees" do
      line_entries = activity_as(@line_user)
      rater_entries = activity_as(@rater_user)

      assert_equal line_entries, rater_entries
      assert_includes rater_entries, "evidence_recorded activity-entry-evidence_recorded-#{@report_item}"
      assert_includes rater_entries, "evidence_recorded activity-entry-evidence_recorded-#{@line_item}"
      assert_includes response.body, REPORT_TITLE
    end

    should "show the recorded manager's manager ratings to the line and to them alike, and keep them from the report" do
      ActsAsTenant.with_tenant(@tenant) do
        @handler.rate_self(@report.id, @framework_id, @cap.stable_id, level_ordinal: 2, frequency: "occasional",
          cycle_id: @cycle_id)
        @handler.rate_as_manager(@report.id, @framework_id, @cap.stable_id, level_ordinal: 2, frequency: "consistent",
          cycle_id: @cycle_id, rated_by_id: @rater.id)
      end

      line_entries = activity_as(@line_user)
      rater_entries = activity_as(@rater_user)
      report_entries = activity_as(@report_user)

      assert_equal line_entries, rater_entries
      assert_equal 1, rater_entries.grep(/\Amanager_rated /).size
      assert_equal line_entries - line_entries.grep(/\Amanager_rated /), report_entries
    end

    should "refuse the recorded manager on the report's assignment in another framework" do
      other, = other_framework_assignment
      sign_in @rater_user
      get assessment_activity_path(other)

      assert_redirected_to assessments_path
      refute_includes response.body, "Elsewhere"
    end

    should "refuse the recorded manager once the report is forgotten" do
      forget_report
      sign_in @rater_user
      get assessment_activity_path(@assignment)

      assert_redirected_to assessments_path
      refute_includes response.body, REPORT_TITLE
      refute_includes response.body, LINE_TITLE
    end
  end

  context "the evidence frame" do
    should "show the recorded manager the cell's evidence a line manager sees" do
      line_cards = post_evidence_as(@line_user, "Line follow-up")
      rater_cards = post_evidence_as(@rater_user, "Rater follow-up")

      assert_equal (titles_for(@report_item, @line_item) + [ "Line follow-up" ]).sort, line_cards.values.sort
      rater_new = rater_cards.keys - line_cards.keys
      assert_equal [ "Rater follow-up" ], rater_cards.values_at(*rater_new)
      assert_equal line_cards, rater_cards.except(*rater_new)
    end

    should "show the recorded manager only their own evidence on the report's assignment in another framework" do
      other, other_cap = other_framework_assignment
      cards = post_evidence_as(@rater_user, "Rater elsewhere", assignment: other, cap: other_cap)

      assert_equal [ "Rater elsewhere" ], cards.values
    end

    should "send a recorded manager who has left to sign in, and record nothing" do
      ActsAsTenant.with_tenant(@tenant) { @rater.update!(status: "inactive") }
      sign_in @rater_user

      assert_no_difference -> { ActsAsTenant.without_tenant { EvidenceItem.count } } do
        post assessment_evidence_index_path(@assignment), params: evidence_params("Rater after leaving"), headers: ACCEPT_STREAM
      end
      assert_redirected_to new_user_session_path
    end

    should "show the recorded manager none of a forgotten report's evidence" do
      forget_report
      sign_in @rater_user
      post assessment_evidence_index_path(@assignment), params: evidence_params("Rater on forgotten"), headers: ACCEPT_STREAM

      assert_redirected_to assessment_path(@assignment)
      refute_includes response.body, REPORT_TITLE
      refute_includes response.body, LINE_TITLE
    end
  end

  context "the evidence link thread" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::Repository.new.with_person_development(@report.id, @framework_id) do |aggregate|
          aggregate.suggest_placements(@report_item, proposals: [
            { capability_stable_id: @cap.stable_id, level_ordinal: 2, valence: "demonstrated", confidence: "0.8",
              rationale: "Shipped it." }
          ], provider: "anthropic", model: "test-model", prompt_version: "v1", generated_at: "2026-11-24T10:00:00Z")
        end
        suggestion_id = EvidencePlacementSuggestion.pending.for_evidence(@report_item).sole.id
        PersonDevelopment::Repository.new.with_person_development(@report.id, @framework_id) do |aggregate|
          aggregate.dismiss_suggestion(suggestion_id, evidence_id: @report_item, dismissed_by_id: @report.id,
            reason: DISMISSAL_REASON)
        end
      end
    end

    should "show the recorded manager the thread and dismissals a line manager sees" do
      line_rows = thread_as(@line_user)
      rater_rows = thread_as(@rater_user)

      assert_equal line_rows, rater_rows
      assert(rater_rows.any? { |row| row.include?(DISMISSAL_REASON) })
    end
  end

  context "posting" do
    should "refuse a comment from the recorded manager outside the line and record nothing" do
      sign_in @rater_user
      assert_no_difference -> { ActsAsTenant.with_tenant(@tenant) { PersonDevelopmentComment.count } } do
        post assessment_comments_path(@assignment),
          params: { comment: { capability_stable_id: @cap.stable_id, level_ordinal: 2, body: "Rater note" } },
          headers: ACCEPT_STREAM
      end

      assert_redirected_to assessment_path(@assignment)
      assert_equal "You are not authorized to perform this action.", flash[:alert]
    end

    should "refuse a self rating from the recorded manager and record nothing" do
      sign_in @rater_user
      post assessment_ratings_path(@assignment),
        params: { rating: { capability_stable_id: @cap.stable_id, level_ordinal: 2, frequency: "consistent" } },
        headers: ACCEPT_STREAM

      assert_response :forbidden
      assert_nil cell_rating&.self_rated_frequency
    end

    should "let the recorded manager rate and show them the cell's evidence a line manager sees" do
      line_title = chip_title_on_page(@line_user)

      sign_in @rater_user
      post assessment_manager_ratings_path(@assignment),
        params: { rating: { capability_stable_id: @cap.stable_id, level_ordinal: 2, frequency: "consistent" } },
        headers: ACCEPT_STREAM

      assert_response :success
      assert_equal "consistent", cell_rating.manager_rated_frequency
      assert_equal "2 feedback items", line_title
      assert_equal line_title, chip_title(response.body)
    end

    should "let the recorded manager align and show them the cell's evidence a line manager sees" do
      ActsAsTenant.with_tenant(@tenant) do
        @handler.rate_self(@report.id, @framework_id, @cap.stable_id, level_ordinal: 2, frequency: "occasional",
          cycle_id: @cycle_id)
        @handler.start_alignment(@report.id, @framework_id, @cycle_id, started_by_id: @rater.id)
      end
      line_title = chip_title_on_page(@line_user)

      sign_in @rater_user
      post assessment_alignment_ratings_path(@assignment),
        params: { rating: { capability_stable_id: @cap.stable_id, level_ordinal: 2, frequency: "consistent" } },
        headers: ACCEPT_STREAM

      assert_response :success
      assert_equal "consistent", cell_rating.aligned_frequency
      assert_equal "2 feedback items", line_title
      assert_equal line_title, chip_title(response.body)
    end
  end

  context "carried ratings" do
    should "list for the recorded manager the cell's new feedback a line manager sees" do
      ActsAsTenant.with_tenant(@tenant) do
        @handler.rate_as_manager(@report.id, @framework_id, @cap.stable_id, level_ordinal: 2, frequency: "occasional",
          cycle_id: @cycle_id, source: "seeded", seeded_from_cycle_id: SecureRandom.uuid_v7, rated_by_id: @rater.id)
      end
      _, line_cards = page_as(@line_user)

      sign_in @rater_user
      get assessment_carried_ratings_path(@assignment, category_id: @category.category_id)

      assert_response :success
      assert_equal titles_for(@report_item, @line_item), line_cards.values.sort
      assert_equal line_cards.values.sort, carried_titles(response.body)
    end
  end

  private

  def build_framework(name)
    framework_id = SecureRandom.uuid_v7
    create(:framework_state, framework_id: framework_id, name: name)
    family = create(:framework_role_family, framework_id: framework_id, name: "Eng")
    role = create(:framework_role, role_family_id: family.role_family_id, name: "SWE", code: "E", track: "ic")
    level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
    category = create(:framework_capability_category, framework_id: framework_id, name: "Thinking", ordinal: 1)
    cap = create(:framework_capability, category_id: category.category_id, name: "Critical Thinking")
    create(:framework_capability_role_binding, capability_id: cap.capability_id, role_id: role.role_id, weight: 1.0)
    create(:framework_behavioural_expectation, capability_id: cap.capability_id, level_ordinal: 2, description: "x")
    [ framework_id, role, level, category, cap ]
  end

  def record(author, framework_id, cap, title)
    evidence_id = SecureRandom.uuid_v7
    PersonDevelopment::CommandHandler.new.record_evidence(@report.id, framework_id, evidence_id,
      capability_stable_id: cap.stable_id, level_ordinal: 2, source: author == @report ? "self" : "manager",
      evidence_type: "project_outcome", content: "#{title} in detail.", author_id: author.id,
      title: title, valence: "demonstrated")
    evidence_id
  end

  def titles_for(*ids)
    ActsAsTenant.with_tenant(@tenant) { EvidenceItem.where(id: ids).pluck(:title).sort }
  end

  def other_framework_assignment
    ActsAsTenant.with_tenant(@tenant) do
      framework_id, role, level, _, cap = build_framework("Elsewhere")
      @handler.assign_to_framework(@report.id, framework_id, role.role_id, level.level_id)
      record(@report, framework_id, cap, "Elsewhere report note")
      record(@line, framework_id, cap, "Elsewhere line note")
      [ PersonFrameworkAssignment.find_by!(person_id: @report.id, framework_id: framework_id), cap ]
    end
  end

  def forget_report
    ActsAsTenant.with_tenant(@tenant) do
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end
  end

  def cell_rating
    ActsAsTenant.with_tenant(@tenant) do
      AssessmentLevelRating.find_by(cycle_id: @cycle_id, person_id: @report.id,
        capability_stable_id: @cap.stable_id, level_ordinal: 2)
    end
  end

  def sign_in(user)
    delete destroy_user_session_path
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end

  def page_as(user)
    sign_in user
    get assessment_path(@assignment, capability: @cap.stable_id, level_ordinal: 2)
    assert_response :success
    html = Nokogiri::HTML(response.body)
    [ entry_ids(html), evidence_cards(html) ]
  end

  def activity_as(user)
    sign_in user
    get assessment_activity_path(@assignment)
    assert_response :success
    entry_ids(Nokogiri::HTML(response.body))
  end

  def post_evidence_as(user, title, assignment: @assignment, cap: @cap)
    sign_in user
    post assessment_evidence_index_path(assignment), params: evidence_params(title, cap), headers: ACCEPT_STREAM
    assert_response :success
    evidence_cards(Nokogiri::HTML(response.body))
  end

  def evidence_params(title, cap = @cap)
    { evidence: { capability_stable_id: cap.stable_id, level_ordinal: 2, evidence_type: "project_outcome",
                  title: title, content: "#{title} in detail.", valence: "demonstrated" } }
  end

  def thread_as(user)
    sign_in user
    get assessment_evidence_link_thread_path(@assignment, @report_item, capability_stable_id: @cap.stable_id,
      level_ordinal: 2)
    assert_response :success
    Nokogiri::HTML(response.body).css("li div.italic").map { |row| row.text.split(" · ").first.squish }
  end

  def chip_title_on_page(user)
    sign_in user
    get assessment_path(@assignment, capability: @cap.stable_id, level_ordinal: 2)
    assert_response :success
    chip_title(response.body)
  end

  def chip_title(body)
    Nokogiri::HTML(body).at_css("##{Views::Assessments::LevelChip.dom_id_for(@cap.stable_id, 2)} span[title]")&.[]("title")
  end

  def carried_titles(body)
    Nokogiri::HTML(body).css("ul li > span.font-medium").map { |span| span.text.squish }.sort
  end

  def entry_ids(html)
    html.css("li[id^='activity-entry-']").map { |li| "#{li['data-kind']} #{li['id']}" }.sort
  end

  def evidence_cards(html)
    html.css("[id^='evidence-']").each_with_object({}) do |card, cards|
      next unless card["id"].match?(/\Aevidence-\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/)

      cards[card["id"]] = card.at_css("p.font-medium")&.text&.squish
    end
  end
end
