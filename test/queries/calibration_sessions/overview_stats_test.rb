# frozen_string_literal: true

require "test_helper"
require_relative "../../support/recorded_manager_helpers"

class CalibrationSessions::OverviewStatsTest < ActiveSupport::TestCase
  include RecordedManagerHelpers

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @framework_id = SecureRandom.uuid_v7
    @cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework_id)
    @role = create(:framework_role, tenant: @tenant)

    @dept_head = create(:person, tenant: @tenant, name: "Dana Dept")
    @em_1 = create(:person, tenant: @tenant, name: "Mia", manager: @dept_head)
    @em_2 = create(:person, tenant: @tenant, name: "Raj", manager: @dept_head)
    @r1 = create(:person, tenant: @tenant, name: "Ivy", manager: @em_1)
    @r2 = create(:person, tenant: @tenant, name: "Omar", manager: @em_2)

    [ @r1, @r2 ].each do |person|
      create(:person_framework_assignment, tenant: @tenant,
             person_id: person.id, framework_id: @framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
             person_id: person.id, level_ordinal: 3, role_id: @role.role_id)
    end

    category = create(:framework_capability_category, tenant: @tenant,
                      framework_id: @framework_id, name: "Thinking")
    @cap_a = capability(category, "Strategic Thinking")
    @cap_b = capability(category, "Delivery")

    @session = create(:calibration_session, tenant: @tenant,
                      cycle_id: @cycle.cycle_id, framework_id: @framework_id,
                      facilitator_id: @dept_head.id, status: "started")
    [ @em_1, @em_2 ].each do |em|
      create(:calibration_session_member, :participant, tenant: @tenant,
             session: @session, person_id: em.id)
    end
    [ @r1, @r2 ].each do |person|
      create(:calibration_session_member, tenant: @tenant,
             session: @session, person_id: person.id)
    end
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  def rate(person, capability, manager:, self_freq: nil, ordinal: 3, source: nil, aligned: nil)
    create(:assessment_level_rating, tenant: @tenant,
           cycle_id: @cycle.cycle_id, person_id: person.id, framework_id: @framework_id,
           capability_stable_id: capability.stable_id, level_ordinal: ordinal,
           manager_rated_frequency: manager, self_rated_frequency: self_freq,
           manager_rating_source: source, aligned_frequency: aligned)
  end

  def row_for(result, rater) = result[:raters].find { it[:participant_id] == rater.id }

  def stats
    CalibrationSessions::OverviewStats.new(session: @session).call
  end

  def capability(category, name)
    cap = create(:framework_capability, tenant: @tenant, category_id: category.category_id, name: name)
    create(:framework_capability_role_binding, tenant: @tenant, capability_id: cap.capability_id, role_id: @role.role_id)
    create(:framework_behavioural_expectation, tenant: @tenant, capability_id: cap.capability_id, level_ordinal: 3)
    cap
  end

  context "tendency strip" do
    should "compute per-rater mean, org delta, distribution, and self gap" do
      rate(@r1, @cap_a, manager: "consistent", self_freq: "consistent")  # Mia: 3.0
      rate(@r1, @cap_b, manager: "consistent")                          # Mia: 3.0
      rate(@r2, @cap_a, manager: "some", self_freq: "consistent")       # Raj: 1.0, self-gap -2
      rate(@r2, @cap_b, manager: "occasional")                          # Raj: 2.0

      result = stats
      assert_equal 2.25, result[:org_mean]

      mia = result[:raters].find { |r| r[:participant_id] == @em_1.id }
      raj = result[:raters].find { |r| r[:participant_id] == @em_2.id }

      assert_equal 3.0, mia[:mean]
      assert_equal 0.75, mia[:org_delta]
      assert_equal 0.0, mia[:self_gap], "self and manager agree"
      assert_equal({ "none" => 0, "some" => 0, "occasional" => 0, "consistent" => 2 }, mia[:distribution])

      assert_equal 1.5, raj[:mean]
      assert_equal(-0.75, raj[:org_delta])
      assert_equal(-2.0, raj[:self_gap], "manager rated two bands below self")
      assert raj[:small_n], "two cells is below the small-n floor"
    end

    should "ignore off-level cells and unrated cells" do
      rate(@r1, @cap_a, manager: "consistent", ordinal: 5) # not the assessed level
      create(:assessment_level_rating, tenant: @tenant, cycle_id: @cycle.cycle_id,
             person_id: @r1.id, framework_id: @framework_id,
             capability_stable_id: @cap_a.stable_id, level_ordinal: 3,
             self_rated_frequency: "consistent") # self only

      mia = stats[:raters].find { |r| r[:participant_id] == @em_1.id }
      assert_equal 0, mia[:cell_count]
      assert_nil mia[:mean]
    end

    should "count evidence backing on rated cells" do
      rate(@r1, @cap_a, manager: "consistent")
      rate(@r1, @cap_b, manager: "consistent")
      # The item factory writes the origin EvidenceLink alongside the row.
      create(:evidence_item, tenant: @tenant, person_id: @r1.id,
             framework_id: @framework_id,
             capability_stable_id: @cap_a.stable_id, level_ordinal: 3)

      mia = stats[:raters].find { |r| r[:participant_id] == @em_1.id }
      assert_equal 0.5, mia[:evidence_pct]
    end
  end

  context "divergence board" do
    should "rank capabilities by residual spread and name them" do
      cap_c = capability(@cap_a.category, "Collaboration")
      # cap_a: genuine disagreement (3.0 vs 0.0). cap_b + cap_c: agreement —
      # they anchor the raters' overall offsets so the correction doesn't
      # absorb the cap_a disagreement as mere tendency.
      rate(@r1, @cap_a, manager: "consistent")
      rate(@r2, @cap_a, manager: "none")
      rate(@r1, @cap_b, manager: "occasional")
      rate(@r2, @cap_b, manager: "occasional")
      rate(@r1, cap_c, manager: "occasional")
      rate(@r2, cap_c, manager: "occasional")

      capabilities = stats[:capabilities]
      assert_equal @cap_a.stable_id, capabilities.first[:stable_id]

      top = capabilities.first
      assert_equal "Strategic Thinking", top[:name]
      assert_equal "Thinking", top[:category_name]
      assert_equal 3.0, top[:spread]
      assert top[:residual_spread] > capabilities.last[:residual_spread]
      assert_equal 3.0, top[:rater_means][@em_1.id][:mean]
      assert_equal 0.0, top[:rater_means][@em_2.id][:mean]
    end

    should "separate rater tendency from expectation ambiguity" do
      # Raj rates everything exactly one band below Mia — pure tendency.
      # After the offset correction, residual spread collapses to ~0.
      rate(@r1, @cap_a, manager: "consistent") # 3
      rate(@r1, @cap_b, manager: "consistent") # 3
      rate(@r2, @cap_a, manager: "occasional") # 2
      rate(@r2, @cap_b, manager: "occasional") # 2

      stats[:capabilities].each do |capability|
        assert_equal 1.0, capability[:spread]
        assert_in_delta 0.0, capability[:residual_spread], 0.01,
          "uniform offset should be fully absorbed by the tendency correction"
        assert_equal 0.0, capability[:divergence_score]
        assert_not capability[:flagged]
      end
    end

    should "not flag agreement between raters with opposite tendencies" do
      # Both raters give cap_a identical means, but their overall
      # tendencies differ (via cap_b). The correction manufactures a
      # residual on cap_a — flagging it as "raters disagree" would be
      # nonsense, so the divergence score bounds it by the raw spread.
      rate(@r1, @cap_a, manager: "occasional")
      rate(@r2, @cap_a, manager: "occasional")
      rate(@r1, @cap_b, manager: "consistent")
      rate(@r2, @cap_b, manager: "none")

      agreement = stats[:capabilities].find { |c| c[:stable_id] == @cap_a.stable_id }
      assert_equal 0.0, agreement[:spread]
      assert agreement[:residual_spread] > 1.0, "correction creates an artificial residual"
      assert_equal 0.0, agreement[:divergence_score]
      assert_not agreement[:flagged]
      assert_equal @cap_b.stable_id, stats[:capabilities].first[:stable_id],
        "real disagreement ranks above corrected-away agreement"
    end

    should "exclude single-rater capabilities and count them" do
      rate(@r1, @cap_a, manager: "consistent")

      result = stats
      assert_empty result[:capabilities]
      assert_equal 1, result[:insufficient_capability_count]
    end
  end

  context "role scope" do
    should "ignore ratings outside the assessed role" do
      rate(@r1, @cap_a, manager: "consistent")
      create_out_of_scope_rating(person_id: @r1.id, cycle: @cycle, level_ordinal: 3, manager_rated_frequency: "none")

      mia = stats[:raters].find { |r| r[:participant_id] == @em_1.id }
      assert_equal 1, mia[:cell_count]
      assert_equal 3.0, mia[:mean]
    end
  end

  context "attribution" do
    should "exclude population members whose rater is not a participant" do
      other_manager = create(:person, tenant: @tenant, name: "Kim Elsewhere")
      outsider_report = create(:person, tenant: @tenant, name: "Ref Point", manager: other_manager)
      create(:person_framework_assignment, tenant: @tenant,
             person_id: outsider_report.id, framework_id: @framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
             person_id: outsider_report.id, level_ordinal: 3, role_id: @role.role_id)
      create(:calibration_session_member, tenant: @tenant,
             session: @session, person_id: outsider_report.id)
      rate(outsider_report, @cap_a, manager: "none")

      result = stats
      assert_nil result[:org_mean], "reference person's ratings never enter the stats"
    end
  end

  # Carried (seeded, unconfirmed) values still count toward every number —
  # they are real data — but each surface marks them so the room can
  # discount an inherited tendency or an unexamined disagreement.
  context "carried-forward provenance" do
    should "count carried cells per rater without changing the mean" do
      rate(@r1, @cap_a, manager: "consistent", source: "seeded")
      rate(@r2, @cap_a, manager: "none")

      mia = stats[:raters].find { |r| r[:participant_id] == @em_1.id }
      raj = stats[:raters].find { |r| r[:participant_id] == @em_2.id }

      assert_equal 1, mia[:carried_count]
      assert_equal 3.0, mia[:mean], "a carried value still counts as data"
      assert_equal 0, raj[:carried_count]
    end

    should "treat only \"seeded\" as carried — nil is a legacy human row" do
      rate(@r1, @cap_a, manager: "consistent", source: nil)
      rate(@r2, @cap_a, manager: "some", source: "human")

      assert_equal [ 0, 0 ], stats[:raters].map { |r| r[:carried_count] }
    end

    should "count carried cells behind each capability comparison" do
      rate(@r1, @cap_a, manager: "consistent", source: "seeded")
      rate(@r2, @cap_a, manager: "none")

      row = stats[:capabilities].find { |c| c[:stable_id] == @cap_a.stable_id }
      assert_equal 1, row[:carried_count]
      assert_equal 2, row[:cell_count]
      assert_equal 3.0, row[:spread], "the divergence is still ranked on real data"
    end

    should "keep two distinct raters in the comparison when their means tie" do
      # When every rater agrees, min == max: the comparison is the whole
      # agreeing set, not one rater picked twice — which would count half
      # the cells and mis-state how much of the row is inherited.
      rate(@r1, @cap_a, manager: "occasional", source: "seeded")  # Mia: 2.0, carried
      rate(@r2, @cap_a, manager: "occasional")                    # Raj: 2.0, fresh

      row = stats[:capabilities].find { |c| c[:stable_id] == @cap_a.stable_id }
      assert_equal 0.0, row[:spread]
      assert_equal 2, row[:cell_count], "both tied raters are in the comparison"
      assert_equal 1, row[:carried_count]
    end

    should "scope the capability count to the raters whose means ARE the spread" do
      # A third rater's carried cell sits in the middle of the range, so it
      # is not part of the comparison the row displays. Counting it would
      # claim the gap is partly inherited when both extremes are vetted.
      mid = add_rater(rater_name: "Sam", report_name: "Mid")

      rate(@r1, @cap_a, manager: "consistent")            # 3.0 — high extreme
      rate(@r2, @cap_a, manager: "none")                  # 0.0 — low extreme
      rate(mid, @cap_a, manager: "some", source: "seeded")  # 1.0 — middle, carried

      row = stats[:capabilities].find { |c| c[:stable_id] == @cap_a.stable_id }
      assert_equal 3, row[:rater_means].size,
        "all three raters must reach the board, or the narrowing is untested"
      assert_equal 3.0, row[:spread]
      assert_equal 0, row[:carried_count], "the middle rater isn't in the comparison"
      assert_equal 2, row[:cell_count], "only the two extreme raters' cells"
    end

    should "count every rater sitting at an extreme, not one per end" do
      # Two raters share the low mean. Both are equally part of the gap on
      # screen, so both belong in the note — picking one of them would let
      # the same data read differently depending on which id sorts first.
      tied = add_rater(rater_name: "Sam", report_name: "Tied")

      rate(@r1, @cap_a, manager: "consistent")        # 3.0 — high extreme
      rate(@r2, @cap_a, manager: "none", source: "seeded")  # 0.0 — low, carried
      rate(tied, @cap_a, manager: "none")             # 0.0 — low, vetted

      row = stats[:capabilities].find { |c| c[:stable_id] == @cap_a.stable_id }
      assert_equal 3, row[:rater_means].size,
        "the tie needs three DISTINCT raters, two of them sharing the low mean"
      assert_equal 3.0, row[:spread]
      assert_equal 3, row[:cell_count], "both low raters are in the comparison"
      assert_equal 1, row[:carried_count]
    end
  end

  context "a forgotten calibrant" do
    setup do
      rate(@r1, @cap_a, manager: "consistent", self_freq: "some")
      rate(@r2, @cap_a, manager: "some")
      @r2.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      @baseline = stats
      @r3 = create(:person, tenant: @tenant, name: "Pax", manager: @em_1)
      other_manager = create(:person, tenant: @tenant, name: "Kim Elsewhere")
      @outsider = create(:person, tenant: @tenant, name: "Ref Point", manager: other_manager)
      [ @r3, @outsider ].each do |person|
        create(:person_framework_assignment, tenant: @tenant, person_id: person.id, framework_id: @framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
               person_id: person.id, level_ordinal: 3, role_id: @role.role_id)
        create(:calibration_session_member, tenant: @tenant, session: @session, person_id: person.id)
        rate(person, @cap_a, manager: "none", self_freq: "consistent")
        rate(person, @cap_b, manager: "none")
      end
      [ @r3, @outsider ].each { it.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }
    end

    should "give a mixed rater the figures of their remembered reports alone, and count them all" do
      after = stats

      assert_equal row_for(@baseline, @em_1).except(:report_count), row_for(after, @em_1).except(:report_count)
      assert_equal 2, row_for(after, @em_1)[:report_count]
      assert_equal @baseline[:org_mean], after[:org_mean]
      assert_equal @baseline[:capabilities], after[:capabilities]
      assert_equal [ 1, 2 ], [ after[:readiness][:cell_count], after[:readiness][:cell_total] ]
    end

    should "give a rater, or a reference group, of only former members its head count and no figure" do
      after = stats
      raj = row_for(after, @em_2)
      reference = after[:readiness][:reference].sole

      assert_equal [ 1, 0, nil, nil, 0, "no_cells" ],
                   raj.values_at(:report_count, :rated_count, :mean, :self_gap, :cell_total, :ready_state)
      assert raj[:distribution].values.all?(&:zero?)
      assert_equal [ 1, 0, 0, nil ], reference.values_at(:person_count, :cell_total, :cell_count, :coverage_pct)
      assert after[:capabilities].none? { it[:capability_stable_id] == @cap_b.stable_id }
    end

    should "keep the head counts adding up to the population" do
      after = stats

      assert_equal 4, after[:raters].sum { it[:report_count] } + after[:readiness][:reference].sum { it[:person_count] }
    end
  end

  # Readiness is cell coverage: every percentage shares one denominator, a
  # person's at-level cells, so one rating moves it and the parts add up.
  def mia_row
    stats[:raters].find { |r| r[:participant_id] == @em_1.id }
  end

  context "readiness" do
    should "move when a single cell is rated" do
      assert_equal 0.0, mia_row[:coverage_pct]

      rate(@r1, @cap_a, manager: "some")

      assert_equal 0.5, mia_row[:coverage_pct], "one of Ivy's two at-level cells"
      assert_equal 2, mia_row[:cell_total]
      assert_equal 1, mia_row[:unrated_count]
      assert_equal "unrated", mia_row[:ready_state]
      assert_equal 0.25, stats[:readiness][:coverage_pct], "one of the population's four cells"
    end

    should "read a fully carried rater as covered, carried, and still to confirm" do
      rate(@r1, @cap_a, manager: "consistent", source: "seeded")
      rate(@r1, @cap_b, manager: "some", source: "seeded")

      row = mia_row
      assert_equal 1.0, row[:coverage_pct]
      assert_equal 1.0, row[:carried_pct]
      assert_equal "to_confirm", row[:ready_state]
      assert_equal 2, row[:carried_count]
    end

    should "read a rater whose carried cells are all agreed as ready, with nothing carried" do
      rate(@r1, @cap_a, manager: "consistent", source: "seeded", aligned: "consistent")
      rate(@r1, @cap_b, manager: "some", source: "seeded", aligned: "occasional")

      row = mia_row
      assert_equal "ready", row[:ready_state]
      assert_equal 0, row[:carried_count]
      assert_equal 0.0, row[:carried_pct]
      assert_equal 1.0, row[:coverage_pct]
    end

    should "keep a rater to confirm while one carried cell is not agreed" do
      rate(@r1, @cap_a, manager: "consistent", source: "seeded", aligned: "consistent")
      rate(@r1, @cap_b, manager: "some", source: "seeded")

      assert_equal "to_confirm", mia_row[:ready_state]
      assert_equal 1, mia_row[:carried_count]
    end

    should "call a rater ready only when every cell is rated and confirmed" do
      rate(@r1, @cap_a, manager: "consistent", source: "human")
      rate(@r1, @cap_b, manager: "some")

      assert_equal "ready", mia_row[:ready_state]
      assert_equal 0.0, mia_row[:carried_pct]
    end

    should "count evidence over every at-level cell, not only the rated ones" do
      rate(@r1, @cap_a, manager: "consistent")
      create(:evidence_item, tenant: @tenant, person_id: @r1.id, framework_id: @framework_id,
             capability_stable_id: @cap_a.stable_id, level_ordinal: 3)
      # Backing on a cell nobody has rated still counts toward coverage.
      create(:evidence_item, tenant: @tenant, person_id: @r1.id, framework_id: @framework_id,
             capability_stable_id: @cap_b.stable_id, level_ordinal: 3)

      row = mia_row
      assert_equal 1.0, row[:evidence_coverage_pct]
      assert_equal 1.0, row[:evidence_pct], "evidence_pct keeps its meaning: of rated cells"
    end

    should "include reference people in the population totals, grouped by their own rater" do
      other_manager = create(:person, tenant: @tenant, name: "Kim Elsewhere")
      outsider = create(:person, tenant: @tenant, name: "Ref Point", manager: other_manager)
      create(:person_framework_assignment, tenant: @tenant, person_id: outsider.id, framework_id: @framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
             person_id: outsider.id, level_ordinal: 3, role_id: @role.role_id)
      create(:calibration_session_member, tenant: @tenant, session: @session, person_id: outsider.id)
      rate(outsider, @cap_a, manager: "none")

      readiness = stats[:readiness]
      assert_equal 6, readiness[:cell_total]
      assert_equal 1, readiness[:cell_count]
      assert_equal [ { rater_id: other_manager.id, person_count: 1, cell_total: 2, cell_count: 1 } ],
                   readiness[:reference].map { |row| row.slice(:rater_id, :person_count, :cell_total, :cell_count) }
    end

    should "group a reference person recorded as having no manager under no rater" do
      other_manager = create(:person, tenant: @tenant, name: "Kim Elsewhere")
      outsider = create(:person, tenant: @tenant, name: "Ref Point", manager: other_manager)
      create(:person_framework_assignment, tenant: @tenant, person_id: outsider.id, framework_id: @framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
             person_id: outsider.id, level_ordinal: 3, role_id: @role.role_id)
      create(:calibration_session_member, tenant: @tenant, session: @session, person_id: outsider.id)
      record_manager(outsider, @framework_id, nil)

      assert_equal [ nil ], stats[:readiness][:reference].map { |row| row[:rater_id] }
    end

    should "ignore ratings outside the assessed role" do
      create_out_of_scope_rating(person_id: @r1.id, cycle: @cycle, level_ordinal: 3, manager_rated_frequency: "none")

      assert_equal 0.0, mia_row[:coverage_pct]
      assert_equal 2, mia_row[:cell_total], "the other role's cell is not in the denominator either"
    end

    should "never round a share onto an edge the counts haven't reached" do
      overview = CalibrationSessions::OverviewStats.new(session: @session)

      assert_equal 0.99, overview.send(:share, 249, 250), "one unrated cell is not 100% rated"
      assert_equal 0.01, overview.send(:share, 1, 250), "one carried cell is not 0% carried"
      assert_equal 1.0, overview.send(:share, 250, 250)
    end

    should "give a person who is not enrolled no cells" do
      AssessmentCycleEnrollment.where(person_id: @r1.id).delete_all

      assert_equal 0, mia_row[:cell_total]
      assert_nil mia_row[:coverage_pct]
      assert_equal "no_cells", mia_row[:ready_state]
    end
  end

  # A further rater on the grid: a participant EM plus one enrolled report.
  # Membership is what puts them there — without it `rater_for` slices them
  # out and any assertion about a third rater is trivially true.
  def add_rater(rater_name:, report_name:)
    em = create(:person, tenant: @tenant, name: rater_name, manager: @dept_head)
    create(:calibration_session_member, :participant, tenant: @tenant,
           session: @session, person_id: em.id)
    report = create(:person, tenant: @tenant, name: report_name, manager: em)
    create(:calibration_session_member, tenant: @tenant,
           session: @session, person_id: report.id)
    create(:person_framework_assignment, tenant: @tenant,
           person_id: report.id, framework_id: @framework_id)
    create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
           person_id: report.id, level_ordinal: 3, role_id: @role.role_id)
    report
  end
end
