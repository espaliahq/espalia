# frozen_string_literal: true

require "test_helper"

class Views::CalibrationSessions::CohortViewTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @session = create(:calibration_session, tenant: @tenant, cycle_id: SecureRandom.uuid_v7,
                      framework_id: SecureRandom.uuid_v7, status: "started")
    @ivy = create(:person, tenant: @tenant, name: "Ivy")
    @rater = create(:person, tenant: @tenant, name: "Mia")
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def headers(cohorts)
    controller = ApplicationController.new
    controller.request = ActionDispatch::TestRequest.create
    view = Views::CalibrationSessions::CohortView.new(
      session: @session, cohorts:, raters: [ { participant_id: @rater.id } ], people: { @ivy.id => @ivy, @rater.id => @rater }
    )
    html = Nokogiri::HTML5.fragment(controller.view_context.render(view))
    definition = Views::CalibrationSessions::Glossary::TERMS[:cohort_median][:definition]
    html.css("span.text-xs.text-muted").map { it.text.sub(definition, "").squish }
  end

  def dot
    { person_id: @ivy.id, rater_id: @rater.id, ordinal: 3, pct: 90, rated: 2, total: 2, unlock_target: 1,
      unlocked: true, carried_count: 0, carried_majority: false }
  end

  should "count former members at a level and say how many its median is over" do
    texts = headers([
      { ordinal: 3, head_count: 2, median_pct: 90, people: [ dot ] },
      { ordinal: 4, head_count: 1, median_pct: nil, people: [] }
    ])

    assert_includes texts, "2 people · median 90% over 1"
    assert_includes texts, "1 person"
  end

  should "count only unlocked dots in what the median is over" do
    gated = dot.merge(person_id: SecureRandom.uuid_v7, pct: nil, unlocked: false)

    assert_includes headers([ { ordinal: 3, head_count: 3, median_pct: 90, people: [ dot, gated ] } ]),
                    "3 people · median 90% over 1"
  end

  should "say nothing extra when everyone at the level has a score" do
    assert_includes headers([ { ordinal: 3, head_count: 1, median_pct: 90, people: [ dot ] } ]), "1 person · median 90%"
  end
end
