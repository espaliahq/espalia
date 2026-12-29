# frozen_string_literal: true

require "test_helper"

class Tenant::OrgGraphsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @admin_user = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
    end
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    should "show the unit tree, the opened unit's sub-units and the people in no team" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path

      assert_response :success
      page = Nokogiri::HTML5(response.body)
      assert_equal %w[Engineering Checkout Payments Platform],
                   page.css("nav[aria-labelledby='org-graph-tree-label'] a[href*='unit=']").map { |a| a.at_css("span span").text }
      assert_equal "Engineering", page.at_css("#org-graph-unit").text
      assert page.at_css("#unit-#{org[:platform]}")
      assert_includes page.at_css("#in-no-team").text, "Ezra Pell"
      assert_not_includes response.body, "Faye Lumen"
    end

    should "refuse an activity page past the last, however large, and show the last" do
      org = build_org_graph(@tenant)
      last = OrgGraph::ActivityFeed::MAX_PAGE

      [ last + 1, 2**63 ].each do |activity_page|
        sign_in @admin_user # a refused request saves no session
        get tenant_org_graph_path(unit: org[:platform], activity_page:)

        assert_response :bad_request
      end
      sign_in @admin_user
      get tenant_org_graph_path(unit: org[:platform], activity_page: last)
      assert_response :success
    end

    should "show the first activity page when none is asked for, or one before it" do
      org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        26.times { |i| structure.rename_unit(org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
      end

      pages = [ nil, 0, -1 ].map do |activity_page|
        get tenant_org_graph_path(unit: org[:platform], activity_page:)
        Nokogiri::HTML5(response.body).css("nav[aria-label='Activity pages'] a").map { [ it.text, it["href"] ] }
      end

      assert_equal [ [ [ "Older", tenant_org_graph_path(unit: org[:platform], activity_page: 2) ] ] ] * 3, pages
    end

    should "read a malformed activity page as the first" do
      org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        26.times { |i| structure.rename_unit(org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
      end

      pages = [ "2oops", "1001oops", [ "2" ], { x: "1" } ].map do |activity_page|
        get tenant_org_graph_path(unit: org[:platform]), params: { activity_page: }
        assert_response :success
        Nokogiri::HTML5(response.body).css("nav[aria-label='Activity pages'] a").map { [ it.text, it["href"] ] }
      end

      assert_equal [ [ [ "Older", tenant_org_graph_path(unit: org[:platform], activity_page: 2) ] ] ] * 4, pages
    end

    should "show each member's title, allocation and level, and the same for the people in no team" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path(unit: org[:payments])

      assert_select "#unit-#{org[:payments]}", text: /Engineer/
      assert_select "#unit-#{org[:payments]}", text: /100%/
      assert_select "#unit-#{org[:payments]}", text: /L4/
      assert_select "##{Views::Tenant::OrgGraph::Tray::ID}", text: /Analyst L3/
    end

    should "open the unit named in the query" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path(unit: org[:checkout])

      assert_equal "Checkout", Nokogiri::HTML5(response.body).at_css("#org-graph-unit").text
      assert_select "a[aria-current='page']", text: /Checkout/
    end

    should "sum up what is beneath the opened unit in taxonomy order, whatever the tree order" do
      org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .create_unit(SecureRandom.uuid_v7, "Atlas", level_id: org[:squad],
                                                      parent_id: org[:engineering], effective_on: "2026-01-01")
      end

      get tenant_org_graph_path

      assert_includes response.body, "4 people, 2 teams, 2 squads"
    end

    should "warn about the people in no team only while someone is in it" do
      org = build_org_graph(@tenant)
      tray_link = "nav[aria-labelledby='org-graph-tree-label'] a[href='#in-no-team']"

      get tenant_org_graph_path
      page = Nokogiri::HTML5(response.body)
      assert_includes page.at_css(tray_link)["class"].split, "text-warning"
      assert_includes page.at_css("#in-no-team")["class"].split, "border-warning"
      assert_includes page.at_css("#in-no-team-heading")["class"].split, "text-warning"

      ActsAsTenant.with_tenant(@tenant) do
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        Person.active.in_no_unit.each do |person|
          handler.record_person(person.id, **OrgGraphFixture::PROVENANCE, employment_status: "employed") unless org.value?(person)
          handler.set_membership(person.id, org[:platform], **OrgGraphFixture::PROVENANCE)
        end
      end
      get tenant_org_graph_path
      page = Nokogiri::HTML5(response.body)
      assert_not_includes page.at_css(tray_link)["class"].split, "text-warning"
      assert_not_includes page.at_css("#in-no-team")["class"].split, "border-warning"
      assert_not_includes page.at_css("#in-no-team-heading")["class"].split, "text-warning"
    end

    should "count only the direct members on the opened unit's own card" do
      org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_membership(org[:ezra].id, org[:engineering], **OrgGraphFixture::PROVENANCE)
      end

      get tenant_org_graph_path

      page = Nokogiri::HTML5(response.body)
      assert_includes page.at_css("#unit-#{org[:engineering]}").text, "1 directly"
      assert_includes page.at_css("#unit-#{org[:checkout]}").text, "3 people"
    end

    should "name the provider of a unit the HRIS holds, and only of that one" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path
      assert_includes response.body, "From HiBob, read-only"

      get tenant_org_graph_path(unit: org[:platform])
      assert_not_includes response.body, "read-only"
    end

    should "show the opened unit's activity beside it" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path(unit: org[:platform])

      sidebar = Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}")
      assert_equal "Activity", sidebar.at_css("h2").text
      assert_includes sidebar.text, "Added Ada Quill"
    end

    should "open the activity panel on a first visit, and keep the viewer's choice from the URL or the cookie" do
      build_org_graph(@tenant)
      id = Views::Tenant::OrgGraph::ActivitySidebar::ID

      get tenant_org_graph_path
      assert_select "aside##{id}:not(.hidden)[data-pane-state='open']"
      assert_select "button[aria-controls='#{id}'][aria-expanded='true']"

      cookies[Views::Tenant::OrgGraph::ShowView.sidebar_cookie(@admin_user)] = "closed"
      get tenant_org_graph_path
      assert_select "aside##{id}.hidden[data-pane-state='closed']"
      assert_select "button[aria-controls='#{id}'][aria-expanded='false']"

      get tenant_org_graph_path(sidebar: "open")
      assert_select "aside##{id}:not(.hidden)[data-pane-state='open']"
    end

    should "change an entry back, and return to the unit with a notice" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).first }

      post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: org[:platform] }

      assert_redirected_to tenant_org_graph_path(unit: org[:platform])
      assert_equal "Changed back.", flash[:notice]
      assert entry.reload.changed_back?
    end

    should "change a group back by its cause" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:checkout]).first }

      post change_back_tenant_org_graph_path, params: { cause_id: entry.cause_id, unit: org[:checkout] }

      assert entry.reload.changed_back?
    end

    should "pass each held type's choice to a group's change back, and nothing for a choice that isn't a map" do
      level_id = SecureRandom.uuid_v7
      calls = []
      record = ->(context:, params:) { calls << params }

      Operations::OrgGraph::ChangeBackGroup.stub(:call, record) do
        post change_back_tenant_org_graph_path, params: { cause_id: "plan-apply", held_types: { level_id => "new_id" } }
        post change_back_tenant_org_graph_path, params: { cause_id: "plan-apply", held_types: "new_id" }
      end

      assert_equal [ { cause_id: "plan-apply", held_types: { level_id => "new_id" } }, { cause_id: "plan-apply" } ], calls
    end

    should "return to the page of activity the change was made from" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).first }

      post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: org[:platform], activity_page: "2" }

      assert_redirected_to tenant_org_graph_path(unit: org[:platform], activity_page: "2")
    end

    should "change back and return to the first page when the page is past the last one the feed reads" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).first }
      past_the_last = (OrgGraph::ActivityFeed::MAX_PAGE + 1).to_s

      post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: org[:platform], activity_page: past_the_last }

      assert entry.reload.changed_back?
      assert_redirected_to tenant_org_graph_path(unit: org[:platform])
      follow_redirect!
      assert_response :success
    end

    should "open the first unit, and carry no unit, when the unit in the address isn't a plain value" do
      build_org_graph(@tenant)

      [ { unit: { x: "y" } }, { unit: [ "a" ] } ].each do |params|
        get tenant_org_graph_path, params: params

        assert_response :success
        page = Nokogiri::HTML5(response.body)
        assert_equal "Engineering", page.at_css("#org-graph-unit").text
        assert_empty page.css("input[name='unit']")
        assert_empty page.css("a[href]").map { it["href"] }.grep(/[?&]unit=a(&|\z)/)
      end
    end

    context "with nested values where the page, unit, activity and dates go" do
      setup do
        org = build_org_graph(@tenant)
        @entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).first }
        nested = { a: "1" }
        @params = { entry_id: @entry.id, unit: nested, activity: nested, activity_page: nested, from: nested, to: nested }
      end

      should "change back and return to the org graph" do
        post change_back_tenant_org_graph_path, params: @params

        assert @entry.reload.changed_back?
        assert_redirected_to tenant_org_graph_path
        assert_equal "Changed back.", flash[:notice]
      end

      should "return to the org graph with the reason when the change can't be changed back" do
        refuse = ->(**) { raise Operations::Base::ParameterError, "Creating Platform can't be changed back" }
        Operations::OrgGraph::ChangeBack.stub(:call, refuse) { post change_back_tenant_org_graph_path, params: @params }

        assert_redirected_to tenant_org_graph_path
        assert_equal "Creating Platform can't be changed back", flash[:alert]
      end

      should "return to the org graph with the reason when the inverse change is refused" do
        refuse = ->(**) { raise OrgGraph::Authorization::Refused, "You can't change this unit" }
        Operations::OrgGraph::ChangeBack.stub(:call, refuse) { post change_back_tenant_org_graph_path, params: @params }

        assert_redirected_to tenant_org_graph_path
        assert_equal "You can't change this unit", flash[:alert]
      end
    end

    should "return to the unit with the reason when a change can't be changed back" do
      org = build_org_graph(@tenant)
      created = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).last }

      post change_back_tenant_org_graph_path, params: { entry_id: created.id, unit: org[:platform] }

      assert_redirected_to tenant_org_graph_path(unit: org[:platform])
      assert_equal "Platform has changed since it was created, so its creation can't be changed back", flash[:alert]
    end

    should "show the organisation's activity in the sidebar of a tenant with no units yet" do
      ActsAsTenant.with_tenant(@tenant) do
        editor = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant, name: "Brook Tamsin"))
        AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
      end

      get tenant_org_graph_path

      sidebar = Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}")
      assert_equal "Organisation activity", sidebar.at_css("h2").text
      assert_includes sidebar.text, "Made Brook Tamsin an Org Graph editor"
      assert_includes sidebar.text, "Can't change back: #{OrgGraph::ChangeBackHandler::GRANT}"
    end

    should "name an account with no person in the organisation's activity" do
      ActsAsTenant.with_tenant(@tenant) do
        unlinked = create(:tenant_user, tenant: @tenant)
        AccountGrants::CommandHandler.new.add(:org_graph_editor, unlinked)
        AccountGrants::CommandHandler.new.remove(:org_graph_editor, tenant_user_id: unlinked.id, person_id: nil)
      end

      get tenant_org_graph_path

      sidebar = Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}")
      assert_includes sidebar.text, "Made an account with no person an Org Graph editor"
      assert_includes sidebar.text, "An account with no person is no longer an Org Graph editor"
    end

    should "open the organisation's activity beside a unit, and link back to the unit's" do
      org = build_org_graph(@tenant)

      get tenant_org_graph_path(unit: org[:platform])
      sidebar = Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}")
      assert_equal tenant_org_graph_path(unit: org[:platform], activity: "organisation"),
                   sidebar.at_css("a[href*='activity=organisation']")["href"]

      get tenant_org_graph_path(unit: org[:platform], activity: "organisation")
      sidebar = Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}")
      assert_equal "Organisation activity", sidebar.at_css("h2").text
      assert_includes sidebar.text, "No activity yet"
      assert_includes sidebar.text, "Back to Platform's activity"
    end

    should "return to the organisation's activity when one of its changes can't be changed back" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) do
        editor = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
        AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
        OrgUnitActivity.for_organisation.last
      end

      post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: org[:platform], activity: "organisation" }

      assert_redirected_to tenant_org_graph_path(unit: org[:platform], activity: "organisation")
      assert_equal OrgGraph::ChangeBackHandler::GRANT, flash[:alert].delete_prefix("Can't change back: ")
    end

    should "say so when the tenant has no units" do
      get tenant_org_graph_path

      assert_response :success
      assert_includes response.body, "No units yet"
    end

    should "mark what changed since a date, and keep the window in the tree's links" do
      travel_to Time.zone.parse("2026-01-05 09:00")
      org = build_org_graph(@tenant)
      travel_to Time.zone.parse("2026-03-01 09:00")
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .rename_unit(org[:platform], "Core Platform", effective_on: "2026-02-10")
      end

      get tenant_org_graph_path(from: "2026-02-01")

      page = Nokogiri::HTML5(response.body)
      assert_includes page.at_css("#unit-#{org[:platform]}").text, "was Platform"
      assert_includes page.at_css("#org-graph-comparison").text, "What changed: since 1 Feb"
      assert page.css("nav[aria-labelledby='org-graph-tree-label'] a[href*='unit=']").all? { it["href"].include?("from=2026-02-01") }
      assert_equal [ "2026-02-28", "2026-03-01" ], page.css("#comparison-from, #comparison-to").map { it["max"] }
    end

    should "refuse a reversed range with a message, mark nothing, and carry the dates as typed" do
      build_org_graph(@tenant)

      get tenant_org_graph_path(from: "2026-02-10", to: "2026-02-01")

      assert_response :success
      page = Nokogiri::HTML5(response.body)
      assert_includes page.at_css("#org-graph-comparison [role='status'], #org-graph-comparison [role='alert']").text,
                      "Pick an end date after the date you compare with."
      assert_not page.at_css("nav[aria-labelledby='org-graph-tree-label']").text.include?("was ")
      assert page.css("nav[aria-labelledby='org-graph-tree-label'] a[href*='unit=']").all? { it["href"].include?("from=2026-02-10&to=2026-02-01") },
             "the next page still shows why"
    end

    context "with a window picked" do
      setup do
        @org = build_org_graph(@tenant)
        @window = { from: "2026-02-01", by: "learned" }
      end

      should "keep the window when a change is changed back" do
        entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(@org[:platform]).first }

        get tenant_org_graph_path(unit: @org[:platform], **@window)
        form = Nokogiri::HTML5(response.body).at_css("form[action='#{change_back_tenant_org_graph_path}']")
        assert_equal @window.values, @window.keys.map { form.at_css("input[name='#{it}']")["value"] }

        post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: @org[:platform], **@window }

        assert_redirected_to tenant_org_graph_path(unit: @org[:platform], **@window)
      end

      should "keep the window when paging the activity" do
        get tenant_org_graph_path(unit: @org[:platform], activity_page: "2", **@window)

        newer = Nokogiri::HTML5(response.body).at_css("nav[aria-label='Activity pages'] a")
        assert_equal tenant_org_graph_path(unit: @org[:platform], activity_page: 1, **@window), newer["href"]
      end

      should "keep the window in the links to the unit drawer and a person's drawer" do
        get tenant_org_graph_path(unit: @org[:checkout], **@window)

        page = Nokogiri::HTML5(response.body)
        assert page.at_css("a[href='#{edit_tenant_org_unit_path(@org[:checkout], **@window)}']")
        assert page.at_css("a[href='#{tenant_org_person_path(@org[:brook], unit: @org[:checkout], **@window)}']")
      end
    end
  end

  context "as a non-admin member" do
    setup { sign_in @member_user }

    should "redirect away from the Org Graph, with or without a date" do
      get tenant_org_graph_path(from: "2026-02-01")

      assert_response :redirect
      assert_equal "You are not authorized to perform this action.", flash[:alert]
    end

    should "refuse the organisation's activity, with no unit open or beside one" do
      org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        editor = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant, name: "Rowan Grant"))
        AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
      end

      [ tenant_org_graph_path, tenant_org_graph_path(unit: org[:platform], activity: "organisation") ].each do |path|
        get path

        assert_response :redirect
        assert_equal "You are not authorized to perform this action.", flash[:alert]
        follow_redirect!
        assert_not_includes response.body, "Rowan Grant", path
      end
    end

    should "refuse to change anything back" do
      org = build_org_graph(@tenant)
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(org[:platform]).first }

      post change_back_tenant_org_graph_path, params: { entry_id: entry.id, unit: org[:platform] }

      assert_response :redirect
      assert_equal "You are not authorized to perform this action.", flash[:alert]
      assert_not entry.reload.changed_back?
    end
  end

  context "as an Org Graph editor who isn't an admin" do
    setup do
      editor_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        editor = create(:tenant_user, tenant: @tenant, user: editor_user, role: :member,
                                      person: create(:person, tenant: @tenant, name: "Rowan Grant"))
        AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
      end
      sign_in editor_user
    end

    should "show Settings in the app's own layout" do
      build_org_graph(@tenant)
      get tenant_org_graph_path

      assert_response :success
      assert_select "a[href='#{tenant_org_graph_settings_path}']", text: "Settings"
      assert_not_includes response.body, "Tenant administration"
    end
  end

  context "as a unit owner who isn't an admin" do
    setup do
      @org = build_org_graph(@tenant)
      owner_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        owner = create(:person, tenant: @tenant, name: "Gale Orrin")
        create(:tenant_user, tenant: @tenant, user: owner_user, person: owner, role: :member)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:payments], owner.id, effective_on: "2026-01-01")
        editor = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant, name: "Rowan Grant"))
        AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
      end
      sign_in owner_user
    end

    should "show the units in the app's own layout, with no Settings and no way into a person" do
      get tenant_org_graph_path(unit: @org[:payments])

      assert_response :success
      assert_select "a[href='#{tenant_org_graph_path}']", text: "Organisation"
      assert_select "a", text: "Settings", count: 0
      assert_select "a[href^='#{tenant_org_person_path(@org[:dot])}']", count: 0
      assert_includes response.body, "Dot Fennick"
    end

    should "refuse a change back, by entry or by cause, and write nothing" do
      before = Rails.configuration.event_store.read.count
      [ { entry_id: SecureRandom.uuid_v7 }, { cause_id: SecureRandom.uuid_v7 } ].each do |params|
        post change_back_tenant_org_graph_path, params: params.merge(unit: @org[:payments])

        assert_redirected_to root_path
        assert_equal "You are not authorized to perform this action.", flash[:alert]
      end
      assert_equal before, Rails.configuration.event_store.read.count
    end

    should "offer nothing to change back, and keep the organisation's activity to itself" do
      get tenant_org_graph_path(unit: @org[:payments], activity: "organisation")

      assert_response :success
      assert_select "form[action='#{change_back_tenant_org_graph_path}']", count: 0
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Can't change back/, count: 0
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Rowan Grant/, count: 0
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Added Dot Fennick/
    end

    should "offer an admin a change back in the payments feed the owner is shown, so the owner is really refused one" do
      sign_in @admin_user
      get tenant_org_graph_path(unit: @org[:payments])

      assert_response :success
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Added Dot Fennick/
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Rowan Grant/, count: 0
      assert_select "form[action='#{change_back_tenant_org_graph_path}']", minimum: 1
    end

    should "show each member's name and role, but not their title, allocation or level" do
      get tenant_org_graph_path(unit: @org[:payments])

      assert_select "#unit-#{@org[:payments]}", text: /Dot Fennick/
      assert_select "#unit-#{@org[:payments]}", text: /Engineer|L4|100%/, count: 0
      assert_select "##{Views::Tenant::OrgGraph::Tray::ID}", text: /Ezra Pell/
      assert_select "##{Views::Tenant::OrgGraph::Tray::ID}", text: /Analyst|L3/, count: 0
    end

    should "refuse a person's drawer" do
      get tenant_org_person_path(@org[:dot], unit: @org[:payments])

      assert_response :redirect
      assert_equal "You are not authorized to perform this action.", flash[:alert]
    end
  end

  # Dot and Ezra report to Hale, who owns nothing and edits nothing (#632).
  context "as a manager who isn't an admin, an editor or an owner" do
    setup do
      @org = build_org_graph(@tenant)
      manager_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        manager = create(:person, tenant: @tenant, name: "Hale Brindle")
        create(:tenant_user, tenant: @tenant, user: manager_user, person: manager, role: :member)
        [ :dot, :ezra ].each { @org[it].update!(manager:) }
      end
      sign_in manager_user
    end

    should "show every unit, opening only their reports' drawers, with no title, allocation or level" do
      get tenant_org_graph_path(unit: @org[:payments])

      assert_response :success
      assert_select "a", text: "Settings", count: 0
      assert_select "#unit-#{@org[:payments]} a[href^='#{tenant_org_person_path(@org[:dot])}']", count: 1
      assert_select "#unit-#{@org[:payments]}", text: /Engineer|L4|100%/, count: 0
      assert_select "##{Views::Tenant::OrgGraph::Tray::ID} a[href^='#{tenant_org_person_path(@org[:ezra])}']", count: 1
      assert_select "##{Views::Tenant::OrgGraph::Tray::ID}", text: /Analyst|L3/, count: 0

      get tenant_org_graph_path(unit: @org[:checkout])
      assert_select "a[href^='#{tenant_org_person_path(@org[:brook])}']", count: 0
      assert_includes response.body, "Brook Tamsin"
    end

    should "show a report who has left, or was forgotten, as plain text" do
      ActsAsTenant.with_tenant(@tenant) do
        @org[:dot].update!(status: "inactive")
        @org[:ada].update!(manager: @org[:ezra].manager)
        @org[:ada].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      end

      get tenant_org_graph_path(unit: @org[:payments])
      assert_select "a[href^='#{tenant_org_person_path(@org[:dot])}']", count: 0
      assert_includes response.body, "Dot Fennick"

      get tenant_org_graph_path(unit: @org[:platform])
      assert_select "a[href^='#{tenant_org_person_path(@org[:ada])}']", count: 0
    end
  end

  # Ines's one direct report has left, and Dot reports to that person.
  context "as a skip-level manager whose direct report has left" do
    setup do
      @org = build_org_graph(@tenant)
      manager_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        manager = create(:person, tenant: @tenant, name: "Ines Varga")
        create(:tenant_user, tenant: @tenant, user: manager_user, person: manager, role: :member)
        @org[:dot].update!(manager: create(:person, tenant: @tenant, manager:, status: "inactive"))
      end
      sign_in manager_user
    end

    should "show every unit, opening only the drawers of people below them" do
      get tenant_org_graph_path(unit: @org[:payments])

      assert_response :success
      assert_select "#unit-#{@org[:payments]} a[href^='#{tenant_org_person_path(@org[:dot])}']", count: 1
      assert_select "a[href^='#{tenant_org_person_path(@org[:ezra])}']", count: 0

      get tenant_org_person_path(@org[:dot], unit: @org[:payments])
      assert_response :success
    end
  end
end
