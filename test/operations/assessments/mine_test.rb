# frozen_string_literal: true

require "test_helper"

# Checks the shape of the assessments_mine Operation: which rows belong
# in `own:` vs `direct_reports:`, the embedded payload fields, and that
# strangers (no Person link) get a Pundit denial. The MCP transport
# layer is covered separately by McpServerTest.
class Operations::Assessments::MineTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @user = create(:user)

    ActsAsTenant.with_tenant(@tenant) do
      @person  = create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      @report  = create(:person, tenant: @tenant, manager_id: @person.id, name: "Bob")
      @outside = create(:person, tenant: @tenant, name: "Carol") # not a report
      @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @person, role: :member)

      framework_id = SecureRandom.uuid_v7
      @framework = create(:framework_state, framework_id: framework_id, name: "Engineering")
      rf = create(:framework_role_family, framework_id: framework_id, name: "Eng")
      @role  = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      @level = create(:framework_level, role_id: @role.role_id, ordinal: 2, title: "Mid", code: "E2")

      pd_handler     = PersonDevelopment::CommandHandler.new
      cycles_handler = AssessmentCycles::CommandHandler.new
      pd_handler.assign_to_framework(@person.id,  framework_id, @role.role_id, @level.level_id)
      pd_handler.assign_to_framework(@report.id,  framework_id, @role.role_id, @level.level_id)
      pd_handler.assign_to_framework(@outside.id, framework_id, @role.role_id, @level.level_id)

      @cycle_id = SecureRandom.uuid_v7
      cycles_handler.define_cycle(@cycle_id, framework_id, "Q1", "regular", 1, defined_by: @person.id)
      cycles_handler.enroll(@cycle_id, @person.id, enrolled_by: @person.id)
      cycles_handler.enroll(@cycle_id, @report.id, enrolled_by: @person.id)
    end

    @context = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @person)
  end

  def call_op
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Assessments::Mine.call(context: @context)
    end
  end

  def call_page(**params)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Assessments::Mine.call(context: @context, params:)
    end
  end

  def pages_ids(page) = page[:direct_reports].map { it[:id] } + page[:skip_level_reports].map { it[:id] }

  def walk_from(page)
    pages = []
    pages << call_page(limit: 2, cursor: (pages.last || page)[:next_cursor]) while (pages.last || page)[:next_cursor] && pages.size < 10
    pages
  end

  def walk(limit:)
    pages = [ call_page(limit:) ]
    pages << call_page(limit:, cursor: pages.last[:next_cursor]) while pages.last[:next_cursor] && pages.size < 10
    pages
  end

  context "own" do
    should "include the caller's assignment with framework, role, level and current cycle" do
      result = call_op

      assert_equal 1, result[:own].size
      row = result[:own].first
      assert_equal "Engineering", row.dig(:framework, :name)
      assert_equal "E",  row.dig(:role, :code)
      assert_equal 2,    row.dig(:level, :ordinal)
      assert_equal "Q1", row.dig(:current_cycle, :name)
      assert_equal "open", row.dig(:current_cycle, :status)
      refute row.key?(:assessee), "own rows should not carry an :assessee key"
    end
  end

  context "direct_reports" do
    should "include only direct reports, each with their assessee identity" do
      result = call_op

      report_names = result[:direct_reports].map { |r| r.dig(:assessee, :name) }
      assert_equal [ "Bob" ], report_names
      refute_includes report_names, "Carol", "non-reports must not appear"
    end

    should "return an empty array when the caller has no direct reports" do
      lone_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        lone_person = create(:person, tenant: @tenant, email: lone_user.email)
        tu = create(:tenant_user, tenant: @tenant, user: lone_user, person: lone_person, role: :member)
        ctx = AuthorizationContext.new(user: lone_user, tenant_user: tu, person: lone_person)
        result = Operations::Assessments::Mine.call(context: ctx)
        assert_equal [], result[:direct_reports]
      end
    end
  end

  context "skip_level_reports" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @grand_report = create(:person, tenant: @tenant, manager_id: @report.id, name: "Dave")
        PersonDevelopment::CommandHandler.new.assign_to_framework(
          @grand_report.id, @framework.framework_id, @role.role_id, @level.level_id
        )
      end
    end

    should "include reports-of-reports but never direct reports or outsiders" do
      result = call_op

      skip_names = result[:skip_level_reports].map { |r| r.dig(:assessee, :name) }
      assert_equal [ "Dave" ], skip_names
      assert_equal [ "Bob" ], result[:direct_reports].map { |r| r.dig(:assessee, :name) }
    end

    should "return an empty array for a leaf manager" do
      report_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        tu = create(:tenant_user, tenant: @tenant, user: report_user, person: @report, role: :member)
        ctx = AuthorizationContext.new(user: report_user, tenant_user: tu, person: @report)
        result = Operations::Assessments::Mine.call(context: ctx)
        assert_equal [ "Dave" ], result[:direct_reports].map { |r| r.dig(:assessee, :name) }
        assert_equal [], result[:skip_level_reports]
      end
    end

    should "file a skip-level assignment under direct_reports once it is delegated to the caller" do
      # Dave's manager (Bob) delegates the rating to Alice — the web index
      # files the card under Team, so the MCP payload must match: the
      # assignment moves out of skip_level_reports into direct_reports.
      ActsAsTenant.with_tenant(@tenant) do
        create(:manager_assessment_delegation, tenant: @tenant, person_id: @grand_report.id,
          framework_id: @framework.framework_id, delegate_person_id: @person.id,
          granted_by_id: @report.id)
      end

      result = call_op

      assert_includes result[:direct_reports].map { |r| r.dig(:assessee, :name) }, "Dave"
      assert_equal [], result[:skip_level_reports]
    end
  end

  context "paging (#731)" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @directs = [ PersonFrameworkAssignment.find_by!(person_id: @report.id) ]
        @directs += Array.new(2) do |i|
          create(:person_framework_assignment, tenant: @tenant, framework_id: @framework.framework_id,
            person_id: create(:person, tenant: @tenant, manager_id: @person.id).id, created_at: (i + 1).minutes.from_now)
        end
        @skips = Array.new(2) do |i|
          create(:person_framework_assignment, tenant: @tenant, framework_id: @framework.framework_id,
            person_id: create(:person, tenant: @tenant, manager_id: @report.id).id, created_at: (i + 1).minutes.from_now)
        end
      end
    end

    should "return the line whole across pages, direct reports first, nothing repeated or missed" do
      pages = walk(limit: 2)

      assert_equal 3, pages.size
      assert_equal @directs.map(&:id), pages.flat_map { |p| p[:direct_reports].map { it[:id] } }
      assert_equal @skips.map(&:id), pages.flat_map { |p| p[:skip_level_reports].map { it[:id] } }
      assert pages.all? { |p| p[:own].size == 1 }, "own is whole on every page"
      assert_nil pages.last[:next_cursor]
    end

    should "return one page and a null cursor when the line fits" do
      result = call_op

      assert_equal 3, result[:direct_reports].size
      assert_equal 2, result[:skip_level_reports].size
      assert_nil result[:next_cursor]
    end

    should "refuse a cursor it did not give out" do
      [ "not-a-cursor",
        Operations::KeysetCursor.encode("team", [ "2026-01-01T00:00:00.000000Z", "not-a-uuid" ]),
        Operations::KeysetCursor.encode("team", [ "not-a-time", SecureRandom.uuid ]),
        Operations::KeysetCursor.encode("team", [ "2026-01-01T00:00:00\0", SecureRandom.uuid ]),
        Base64.urlsafe_encode64(%(["team","2026-01-01T00:00:00\xFF","#{SecureRandom.uuid}"]).b, padding: false),
        Operations::KeysetCursor.encode("team", [ "999999-01-01T00:00:00Z", SecureRandom.uuid ]),
        Operations::KeysetCursor.encode("team", [ "-5000-01-01T00:00:00Z", SecureRandom.uuid ]),
        Operations::KeysetCursor.encode("direct", [ "2026-01-01T00:00:00.000000Z", SecureRandom.uuid ]) ].each do |cursor|
        assert_raises(Operations::Base::ParameterError, cursor) { call_page(cursor:) }
      end
    end

    should "list only the caller's own line from a cursor someone else made" do
      stranger = ActsAsTenant.with_tenant(@tenant) do
        create(:person_framework_assignment, tenant: @tenant, framework_id: @framework.framework_id,
          person_id: create(:person, tenant: @tenant).id)
      end
      forged = Operations::KeysetCursor.encode("team", [ "1970-01-01T00:00:00.000000Z", "00000000-0000-0000-0000-000000000000" ])

      result = call_page(cursor: forged)
      ids = result[:direct_reports].map { it[:id] } + result[:skip_level_reports].map { it[:id] }

      assert_equal (@directs + @skips).map(&:id), ids
      assert_not_includes ids, stranger.id
    end

    should "leave out a person who left the line before a later page" do
      first = call_page(limit: 2)
      ActsAsTenant.with_tenant(@tenant) { Person.find(@skips.first.person_id).update_columns(manager_id: nil) }

      rest = call_page(limit: 2, cursor: first[:next_cursor])

      assert_equal [ @directs.last.id ], rest[:direct_reports].map { it[:id] }
      assert_equal [ @skips.last.id ], rest[:skip_level_reports].map { it[:id] }
    end

    should "neither drop nor repeat a row whose delegation is granted between pages" do
      first = call_page(limit: 2)
      ActsAsTenant.with_tenant(@tenant) do
        create(:manager_assessment_delegation, tenant: @tenant, person_id: @skips.last.person_id,
          framework_id: @framework.framework_id, delegate_person_id: @person.id, granted_by_id: @report.id)
      end

      rest = walk_from(first)
      seen = (pages_ids(first) + rest.flat_map { pages_ids(it) })

      assert_equal (@directs + @skips).map(&:id).sort, seen.sort
      assert_includes rest.flat_map { |p| p[:direct_reports].map { it[:id] } }, @skips.last.id
    end

    should "neither drop nor repeat a row whose delegation is revoked between pages" do
      delegation = ActsAsTenant.with_tenant(@tenant) do
        create(:manager_assessment_delegation, tenant: @tenant, person_id: @skips.first.person_id,
          framework_id: @framework.framework_id, delegate_person_id: @person.id, granted_by_id: @report.id)
      end
      first = call_page(limit: 3)
      assert_includes first[:direct_reports].map { it[:id] }, @skips.first.id
      ActsAsTenant.with_tenant(@tenant) { delegation.update!(status: "revoked") }

      seen = pages_ids(first) + walk_from(first).flat_map { pages_ids(it) }

      assert_equal (@directs + @skips).map(&:id).sort, seen.sort
    end

    should "use the default page for a limit that is not positive" do
      result = call_page(limit: 0)

      assert_equal 3, result[:direct_reports].size
      assert_nil result[:next_cursor]
    end
  end

  context "delegated assignments" do
    should "appear under direct_reports for a delegate outside the assessee's chain" do
      delegate_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        delegate = create(:person, tenant: @tenant, name: "Erin") # not in Bob's chain
        tu = create(:tenant_user, tenant: @tenant, user: delegate_user, person: delegate, role: :member)
        create(:manager_assessment_delegation, tenant: @tenant, person_id: @report.id,
          framework_id: @framework.framework_id, delegate_person_id: delegate.id,
          granted_by_id: @person.id)

        ctx = AuthorizationContext.new(user: delegate_user, tenant_user: tu, person: delegate)
        result = Operations::Assessments::Mine.call(context: ctx)

        assert_equal [ "Bob" ], result[:direct_reports].map { |r| r.dig(:assessee, :name) }
        assert_equal [], result[:skip_level_reports]
      end
    end
  end

  context "policy" do
    should "deny callers without a linked Person" do
      stranger_user = create(:user)
      ctx = AuthorizationContext.new(user: stranger_user, tenant_user: nil, person: nil)

      ActsAsTenant.with_tenant(@tenant) do
        assert_raises(Pundit::NotAuthorizedError) do
          Operations::Assessments::Mine.call(context: ctx)
        end
      end
    end
  end
end
