# frozen_string_literal: true

require "test_helper"

# Each read's params, or its reason for being exempt, live in one file per tool
# under forgotten_person_audit/, so lanes adding reads don't edit a shared hash.
module ForgottenPersonAudit
  WALKS = {}
  EXEMPT = {}

  ADD_A_FILE = <<~MSG
    Add test/integration/forgotten_person_audit/<tool>.rb holding either
    `ForgottenPersonAudit.walk("<tool>") { { ...params } }` or `ForgottenPersonAudit.exempt "<tool>", "<reason>"`.
    (Before #218 these sat in one hash in this test; each read now has its own file.)
  MSG

  def self.walk(tool, &params) = WALKS[tool] = params
  def self.exempt(tool, reason) = EXEMPT[tool] = reason
end

Dir[File.join(__dir__, "forgotten_person_audit/*.rb")].each { require it }

# Every MCP read, run over data a forgotten person took part in, must show
# them as a former member: never a blank name, an error or the erased name.
# A new read operation fails here until it is walked or exempted.
class ForgottenPersonAuditTest < ActiveSupport::TestCase
  ERASED_NAME = "Quinn Leaver"
  ERASED_EMAIL = "quinn.leaver@example.com"

  class HeadcountCap < TeamPlanning::RuleKind
    def self.rule_name = "test_headcount_cap"
    def self.description = "The most people a unit may hold"
    def self.default = { cap: 10 }
  end

  setup do
    TeamPlanning::RuleKinds.register(HeadcountCap)
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @fx = build_role_lens_framework(tenant: @tenant)

    @lead_user = create(:user)
    @lead = create(:person, tenant: @tenant, name: "Morgan Lead", email: @lead_user.email)
    @lead_tu = create(:tenant_user, tenant: @tenant, user: @lead_user, person: @lead, role: :admin)
    @alex = create(:person, tenant: @tenant, name: "Alex Example", manager: @lead)
    @quinn = create(:person, tenant: @tenant, name: ERASED_NAME, email: ERASED_EMAIL, manager: @lead)
    create(:person, tenant: @tenant, name: "Riley Report", manager: @quinn)
    create(:tenant_user, tenant: @tenant, user: create(:user, email: ERASED_EMAIL), person: @quinn, org_graph_editor: true,
                         team_planner: true)

    @assignment, @cycle_id = enrol_in_role_lens_framework(@alex, @fx, tenant: @tenant)
    quinn_level = @fx.e_levels.fetch(2).level_id
    pd.assign_to_framework(@quinn.id, @fx.framework_id, @fx.engineer.role_id, quinn_level)

    take_part_as_quinn
    forget_quinn
  end

  teardown do
    ActsAsTenant.current_tenant = nil
    TeamPlanning::RuleKinds.unregister(HeadcountCap)
  end

  should "show a forgotten person as a former member in every read" do
    reads = Operations::Registry.all.select { |op| op.category == :read }
    names = reads.map { |op| Operations::Registry.tool_name_for(op) }
    covered = ForgottenPersonAudit::WALKS.keys + ForgottenPersonAudit::EXEMPT.keys
    assert_empty names - covered, "These reads have no audit file. #{ForgottenPersonAudit::ADD_A_FILE}"
    assert_empty covered - names, "These reads are gone: delete their files from test/integration/forgotten_person_audit"

    reached = reads.filter_map do |op|
      tool = Operations::Registry.tool_name_for(op)
      next if ForgottenPersonAudit::EXEMPT.key?(tool)

      output = op.call(context: lead_context, params: params_for(tool)).as_json
      json = output.to_json
      assert_no_match(/#{ERASED_NAME}|#{Regexp.escape(ERASED_EMAIL)}/o, json, "#{tool} shows the erased identity")
      blank = blank_names(output)
      assert_empty blank, "#{tool} leaves a forgotten person without a name at #{blank.inspect}"
      tool if json.include?(Person::FORMER_MEMBER)
    end

    assert_includes reached, "assessments_evidence_list"
    assert_includes reached, "assessments_comments_list"
    assert_includes reached, "calibration_sessions_get"
    assert_includes reached, "reporting_cycle_cohort"
    assert_includes reached, "frameworks_suggestion_get"
    assert_includes reached, "org_graph_activity"
    assert_includes reached, "org_graph_person_get"
    assert_includes reached, "tenants_pay_bands"
    assert_includes reached, "tenants_exchange_rates"
    assert_includes reached, "tenants_planning_rules"
    assert_includes reached, "team_planning_plan_members"
    assert_includes reached, "team_planning_baseline"
    assert_includes reached, "team_planning_overrides"
    assert_includes reached, "team_planning_history"
    assert_not_includes reached, "assessments_feedback_recipients", "a search for the stand-in offers them"

    editors = Operations::OrgGraph::Editors.call(context: lead_context, params: {})
    assert_equal [ @alex.id, @lead.id ], (editors[:editors] + editors[:admins]).map { it[:person_id] }, "org_graph_editors lists a forgotten editor"
    assert_equal Person::FORMER_MEMBER, editors[:editors].sole[:added_by], "org_graph_editors names who made Alex an editor"
    planners = Operations::TeamPlanning::Planners.call(context: lead_context, params: {})
    assert_equal [ @alex.id, @lead.id ], (planners[:planners] + planners[:admins]).map { it[:person_id] }, "team_planning_planners lists a forgotten planner"
    assert_equal Person::FORMER_MEMBER, planners[:planners].sole[:added_by], "team_planning_planners names who made Alex a planner"
    organisation = Operations::OrgGraph::Activity.call(context: lead_context, params: {}).as_json.to_json
    assert_no_match(/#{ERASED_NAME}|#{Regexp.escape(ERASED_EMAIL)}/o, organisation, "org_graph_activity shows the erased identity with no unit")
    assert_includes organisation, Person::FORMER_MEMBER, "org_graph_activity with no unit names who made Alex an editor"

    as_of = Operations::OrgGraph::AsOf.call(context: lead_context, params: params_for("org_graph_as_of"))
    assert_equal [ @quinn.id ], as_of[:people].map { it[:id] }, "org_graph_as_of reads an empty Org Graph here"
    baseline = Operations::TeamPlanning::Baseline.call(context: lead_context, params: { plan_id: @plan_id })
    assert_equal [ @quinn.id ], baseline[:people].map { it[:id] }, "team_planning_baseline reads an empty Org Graph here"
    assert_equal [ @quinn.id ], baseline[:units].sole[:owner_ids]
    assert_equal Person::FORMER_MEMBER, baseline[:names].fetch(@quinn.id)
    changes = Operations::OrgGraph::ChangesBetween.call(context: lead_context, params: params_for("org_graph_changes_between"))
    assert_includes changes[:changes].map { it[:person_id] }, @quinn.id, "org_graph_changes_between reads an empty Org Graph here"
    team = Operations::Assessments::TeamCapabilities.call(context: lead_context, params: params_for("assessments_team_capabilities"))
    assert_equal [ 2, 1, 0, nil ],
                 [ team[:in_view], team[:former_members], team[:scored],
                   team[:capabilities].find { it[:stable_id] == @fx.shared.stable_id }&.dig(:score) ],
                 "assessments_team_capabilities counts a forgotten person in the team and builds no figure from them"
    rates = Operations::Tenants::ExchangeRates.call(context: lead_context, params: {})
    assert_equal Person::FORMER_MEMBER, rates[:reference_currency][:updated_by], "tenants_exchange_rates names the reference currency's editor"
  end

  private

  def pd = PersonDevelopment::CommandHandler.new

  def lead_context = AuthorizationContext.new(user: @lead_user, tenant_user: @lead_tu, person: @lead)

  def take_part_as_quinn
    cell = { capability_stable_id: @fx.shared.stable_id, level_ordinal: 2 }
    @evidence_id = evidence_id = SecureRandom.uuid_v7
    pd.record_evidence(@alex.id, @fx.framework_id, evidence_id, **cell, source: "peer",
      evidence_type: "peer_feedback", content: "Paired on the incident review", author_id: @quinn.id,
      valence: "demonstrated")
    pd.post_comment(@alex.id, @fx.framework_id, SecureRandom.uuid_v7, commentable_type: "evidence_link",
      body: "Happy to add more", author_id: @quinn.id, evidence_id: evidence_id, **cell)
    pd.request_evidence(@alex.id, @fx.framework_id, SecureRandom.uuid_v7, requested_by_id: @lead.id,
      requestee_person_id: @quinn.id, **cell)
    pd.rate_self(@quinn.id, @fx.framework_id, @fx.shared.stable_id, level_ordinal: 2,
      frequency: "consistent", cycle_id: @cycle_id)

    @session_id = SecureRandom.uuid_v7
    Rails.configuration.event_store.with_metadata(tenant_id: @tenant.id) do
      AssessmentCycles::CalibrationCommandHandler.new.define_session(
        @session_id, @cycle_id, @fx.framework_id, "Engineering calibration", 1,
        facilitator_id: @lead.id, participant_ids: [ @quinn.id ], calibrant_person_ids: [ @alex.id ]
      )
    end

    suggest_as_quinn
    place_quinn_in_the_org_graph
    plan_with_quinn
    grant_as_quinn
    erased = User.find_by!(email: ERASED_EMAIL)
    add_pay_band!(level: @fx.e_levels.fetch(2), currency: "AUD", period: "year", minimum: 1, midpoint: 2, maximum: 3,
                    updated_by: erased)
    add_planning_input!(:exchange_rates, from_currency: "NZD", to_currency: "AUD", rate: 1, applies_from: Date.current, updated_by: erased)
    add_planning_input!(:reference_currencies, currency: "AUD", updated_by: erased)
    add_planning_input!(:planning_rule_defaults, rule: "test_headcount_cap", value: { cap: 4 }, updated_by: erased)
  end

  def place_quinn_in_the_org_graph
    system = OrgGraph::Authorization::SYSTEM
    structure = OrgGraph::StructureCommandHandler.new(actor: system)
    level_id = SecureRandom.uuid_v7
    @unit_id = SecureRandom.uuid_v7
    structure.define_taxonomy([ { level_id:, name: "Squad" } ], effective_on: Date.current)
    structure.create_unit(@unit_id, "Payments", level_id:, effective_on: Date.current)
    OrgGraph::CommandHandler.new(actor: system).tap do |handler|
      handler.record_person(@quinn.id, provider: "espalia", effective_on: Date.current, employment_status: "employed")
      handler.set_membership(@quinn.id, @unit_id, provider: "espalia", effective_on: Date.current)
    end
    structure.add_unit_owner(@unit_id, @quinn.id, effective_on: Date.current)
  end

  # Quinn joins while still in the organisation, as an editor of the lead's
  # plan, sets a rule in one of its scenarios, removes another, is the last to grant the lead
  # the see-pay right, and archives another of the lead's plans.
  def plan_with_quinn
    @plan_id = SecureRandom.uuid_v7
    @scenario_id = SecureRandom.uuid_v7
    TeamPlanning::CommandHandler.new(actor: lead_context).tap do |handler|
      handler.create_plan(@plan_id, name: "Next year", base_on: Date.current + 1)
      handler.add_member(@plan_id, @quinn.id, role: "editor")
      handler.fork_scenario(@plan_id, @scenario_id, parent_id: @plan_id, relation: "then", name: "Q1", ends_on: Date.current + 90)
    end
    TeamPlanning::CommandHandler.new(actor: lead_context).grant_see_pay(@plan_id, @quinn.id)
    quinn = AuthorizationContext.new(user: User.find_by(email: ERASED_EMAIL), tenant_user: TenantUser.find_by(person_id: @quinn.id), person: @quinn)
    TeamPlanning::CommandHandler.new(actor: quinn).tap do |handler|
      handler.withdraw_see_pay(@plan_id, @lead.id)
      handler.grant_see_pay(@plan_id, @lead.id)
    end
    TeamPlanning::CommandHandler.new(actor: quinn).set_change(@plan_id, TeamPlanning::Events::RuleSet, scenario_id: @scenario_id, subject_id: @plan_id,
                                                                                                       end_state: { rule: "test_headcount_cap", value: { cap: 4 } })
    removed_by_quinn(quinn)
    archived_by_quinn(quinn)
  end

  # A scenario Quinn forks and removes, so the removed list names its remover.
  def removed_by_quinn(quinn)
    dropped = SecureRandom.uuid_v7
    TeamPlanning::CommandHandler.new(actor: quinn).tap do |handler|
      handler.fork_scenario(@plan_id, dropped, parent_id: @scenario_id, relation: "instead", name: "Dropped")
      handler.remove_scenario(@plan_id, dropped)
    end
  end

  # Quinn makes Alex an Org Graph editor and a planner, so each list and the
  # organisation's activity name who gave the grant.
  def grant_as_quinn
    alex = create(:tenant_user, tenant: @tenant, person: @alex)
    grants = AccountGrants::CommandHandler.new
    AccountGrants::Aggregate::GRANTS.each { grants.add(it, alex, added_by_id: @quinn.id) }
  end

  # A second plan, which Quinn archives, so the plan read names its archiver.
  def archived_by_quinn(quinn)
    @archived_plan_id = SecureRandom.uuid_v7
    TeamPlanning::CommandHandler.new(actor: lead_context).tap do |handler|
      handler.create_plan(@archived_plan_id, name: "Last year", base_on: Date.current + 1)
      handler.add_member(@archived_plan_id, @quinn.id, role: "editor")
    end
    TeamPlanning::CommandHandler.new(actor: quinn).archive_plan(@archived_plan_id)
  end

  def suggest_as_quinn
    handler = Frameworks::CommandHandler.new
    @suggested_framework_id = SecureRandom.uuid_v7
    capability_id = SecureRandom.uuid_v7
    category_id = SecureRandom.uuid_v7
    @suggestion_id = SecureRandom.uuid_v7
    handler.create_framework(@suggested_framework_id, "Design")
    handler.add_capability_category(@suggested_framework_id, category_id, "Craft")
    handler.add_capability(@suggested_framework_id, capability_id, SecureRandom.uuid_v7, category_id, "Critique")
    handler.add_collaborator(@suggested_framework_id, @quinn.id.to_s, "owner", added_by: @lead.id.to_s)
    handler.publish_version(@suggested_framework_id, "seed")
    handler.suggest_edit(@suggested_framework_id, @suggestion_id, "capability", capability_id,
                         "description", "Gives specific feedback", @quinn.id.to_s, mode: :suggesting)
    handler.comment_on_suggestion(@suggested_framework_id, @suggestion_id, SecureRandom.uuid_v7,
                                  body: "Open to edits", author_id: @quinn.id.to_s)
  end

  # The row as OrgGraph::Forgetting#erase_identifiers leaves it.
  def forget_quinn
    @quinn.update_columns(name: Person::FORMER_MEMBER, email: nil, external_id: nil, hris_raw_data: nil,
                          forgotten_at: Time.current)
    TenantUser.where(person_id: @quinn.id).update_all(person_id: nil, user_id: nil, forgotten_at: Time.current)
  end

  def params_for(tool) = instance_exec(&ForgottenPersonAudit::WALKS.fetch(tool))

  def assessment = { assignment_id: @assignment.id }
  def cell = { **assessment, capability_stable_id: @fx.shared.stable_id, level_ordinal: 2 }
  def framework = { framework_id: @fx.framework_id }
  def cycle = { cycle_id: @cycle_id }

  # Paths to a name beside the forgotten person's id that is blank.
  def blank_names(node, path = [])
    case node
    when Hash
      own = node.values.include?(@quinn.id) ? node.select { |key, value| key.to_s.end_with?("name") && value.blank? } : {}
      own.keys.map { |key| (path + [ key ]).join(".") } +
        node.flat_map { |key, value| blank_names(value, path + [ key ]) }
    when Array then node.each_with_index.flat_map { |value, i| blank_names(value, path + [ i ]) }
    else []
    end
  end
end
