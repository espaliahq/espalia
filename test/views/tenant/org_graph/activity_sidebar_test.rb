# frozen_string_literal: true

require "test_helper"

class Views::Tenant::OrgGraph::ActivitySidebarTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    travel_to Time.zone.parse("2026-11-01 09:00")
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @user = create(:user)
    @admin = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user, role: :admin) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def render_sidebar(unit_id, page: 1, as: @admin)
    as_tenant do
      context = AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person)
      feed = OrgGraph::ActivityFeed.new(unit: OrgUnit.find(unit_id), actor: context, page:)
      controller = ApplicationController.new
      controller.request = ActionDispatch::TestRequest.create
      Nokogiri::HTML5(controller.view_context.render(Views::Tenant::OrgGraph::ActivitySidebar.new(feed:, organisation: true)))
    end
  end

  def handler(**options) = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, **options)

  should "list the unit's groups newest first, each with who, when it took effect and when it was learned" do
    travel_to Time.zone.parse("2027-03-01 09:00")
    rows = render_sidebar(@org[:platform]).css("ol > li")

    assert_equal [ "Added Brook Tamsin", "Added Ada Quill", "Created the unit" ], rows.map { it.at_css("p").text }
    assert_match(/\AEspalia · took effect 5 Jan 2026, learned/, rows.first.css("p")[1].text)
    assert_equal "2026-01-05", rows.first.at_css("time")["datetime"]
  end

  should "say when a change was learned, in the tenant's day and time, ahead of UTC and behind it" do
    { "Asia/Tokyo" => "learned 12 Dec at 00:05", "America/Los_Angeles" => "learned 11 Dec at 07:05" }.each do |zone, learned|
      @tenant.update!(time_zone: zone)
      travel_to Time.utc(2026, 12, 11, 15, 5) do
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).rename_unit(@org[:platform], "Platform #{zone}", effective_on: "2026-02-01") }
        assert_includes render_sidebar(@org[:platform]).at_css("ol > li").css("p")[1].text, learned, zone
      end
    end
  end

  should "give the clock its own date when a change of zone across the date line leaves no zone showing the day" do
    @tenant.update!(time_zone: "Pacific/Kiritimati")
    travel_to(Time.utc(2026, 12, 10)) { @tenant.update!(time_zone: "Etc/GMT+12") }
    @tenant.reload
    travel_to Time.utc(2026, 12, 10, 10, 5) do
      as_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).rename_unit(@org[:platform], "Platform across the line", effective_on: "2026-02-01") }
      assert_includes render_sidebar(@org[:platform]).at_css("ol > li").css("p")[1].text, "learned 10 Dec (9 Dec at 22:05)"
    end
  end

  should "say a unit's type changed, from what to what, and offer to change it back" do
    pods = SecureRandom.uuid_v7
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.add_level(pods, "Pod", parent_ids: [ @org[:team] ], top: false, effective_on: "2026-01-01")
      structure.change_unit_kind(@org[:payments], pods, effective_on: Date.current)
    end
    row = render_sidebar(@org[:payments]).at_css("ol > li")

    assert_equal "Changed its type from Squad to Pod", row.at_css("p").text
    assert_equal "Change it back", row.at_css("form button").text
  end

  should "offer change it back where it would work, and give the reason where it wouldn't" do
    rows = render_sidebar(@org[:platform]).css("ol > li")

    form = rows.first.at_css("form")
    assert_equal "/tenant/org_graph/change_back", form["action"]
    assert_equal OrgUnitActivity.find_by(id: form.at_css("input[name='entry_id']")["value"]).person_id, @org[:brook].id
    assert_equal "Change it back", form.at_css("button").text
    assert_nil rows.last.at_css("form")
    assert_includes rows.last.text, "Can't change back: Platform has changed since it was created, so its creation can't be changed back"
  end

  should "open a group's parts, change it back by its cause, and say it reaches every unit it touched" do
    as_tenant do
      handler(cause_id: "request-1").tap do |request|
        request.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-02-01")
        request.move_membership(@org[:dot].id, @org[:payments], @org[:platform], effective_on: "2026-02-01")
      end
    end

    group = render_sidebar(@org[:platform]).at_css("ol > li")

    assert_equal "Moved 2 people in", group.at_css("p").text
    assert_equal "Show 2 parts", group.at_css("details summary").text
    assert_equal [ "Moved Dot Fennick in from Payments", "Moved Cyril Moss in from Checkout" ],
      group.css("details li > p:first-child").map(&:text)
    assert_equal 2, group.css("details form input[name='entry_id']").size
    whole = group.css("> form").last
    assert_equal [ "request-1", "Change it all back" ], [ whole.at_css("input[name='cause_id']")["value"], whole.text.strip ]
    assert_includes group.text, "This changes it back in all 3 units it touched."
  end

  should "change one part back by its cause when that cause reached other units too" do
    as_tenant do
      handler(cause_id: "request-2").move_membership(@org[:cyril].id, @org[:checkout], @org[:platform],
                                                     effective_on: "2026-02-01")
    end

    group = render_sidebar(@org[:platform]).at_css("ol > li")

    assert_equal "Moved Cyril Moss in from Checkout", group.at_css("p").text
    form = group.at_css("form")
    assert_equal [ "request-2", "Change it all back" ], [ form.at_css("input[name='cause_id']")["value"], form.text.strip ]
    assert_nil form.at_css("input[name='entry_id']")
    assert_includes group.text, "This changes it back in all 2 units it touched."
  end

  should "offer to change a request back whole once its part changed back alone was restored" do
    as_tenant do
      handler(cause_id: "request-2").move_membership(@org[:cyril].id, @org[:checkout], @org[:platform],
                                                     effective_on: "2026-02-01")
      move = OrgUnitActivity.find_by!(cause_id: "request-2", unit_id: @org[:platform])
      OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_back(move)
      OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                 .change_back(OrgUnitActivity.find_by!(changes_back_id: move.event_id, unit_id: @org[:platform]))
    end

    group = render_sidebar(@org[:platform]).at_css("li#activity-request-2")

    assert_not_includes group.text, "Changed back"
    assert_equal "Change it all back", group.at_css("form").text.strip
  end

  should "point a restored part to its restoration while another part stays changed back" do
    restored = as_tenant do
      handler(cause_id: "request-4").tap do |request|
        request.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-02-01")
        request.move_membership(@org[:dot].id, @org[:payments], @org[:platform], effective_on: "2026-02-01")
      end
      cyril, dot = [ @org[:cyril], @org[:dot] ].map { OrgUnitActivity.find_by!(cause_id: "request-4", unit_id: @org[:platform], person_id: it.id) }
      change_back = -> { OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_back(it) }
      change_back.call(cyril)
      change_back.call(OrgUnitActivity.find_by!(changes_back_id: cyril.event_id, unit_id: @org[:platform]))
      change_back.call(dot)
      cyril
    end

    part = render_sidebar(@org[:platform]).at_css("li#activity-entry-#{restored.id}")

    assert_includes part.text, "Can't change back: This was restored after its change back; change that restoration back instead"
  end

  should "show a plan reference, and mark a change already changed back" do
    entry = as_tenant do
      handler.set_membership(@org[:ezra].id, @org[:platform], provider: "espalia", effective_on: "2026-02-01",
                                                               plan_id: "plan-7", plan_change_id: "change-3")
      OrgUnitActivity.for_unit(@org[:platform]).first
    end
    as_tenant { OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_back(entry) }

    row = render_sidebar(@org[:platform]).css("ol > li")[1]

    assert_includes row.text, "From plan plan-7, change change-3"
    assert row.at_css(".tone-neutral")&.text == "Changed back"
    assert_nil row.at_css("form")
  end

  should "shorten a UUID plan reference to its random tail, keeping the whole id in its title" do
    plan_id = "0193a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"
    as_tenant do
      handler.set_membership(@org[:ezra].id, @org[:platform], provider: "espalia", effective_on: "2026-02-01",
                                                               plan_id:)
    end

    code = render_sidebar(@org[:platform]).at_css("ol > li code")

    assert_equal "…2e3f4a5b", code.text
    assert_equal plan_id, code["title"]
  end

  should "name a forgotten person as a former member" do
    as_tenant { @org[:brook].update_columns(name: Person::FORMER_MEMBER, forgotten_at: Time.current) }

    assert_equal "Added Former member", render_sidebar(@org[:platform]).at_css("ol > li p").text
  end

  should "say so when the unit has no activity yet" do
    as_tenant { OrgUnitActivity.where(unit_id: @org[:platform]).delete_all }

    sidebar = render_sidebar(@org[:platform])

    assert_includes sidebar.text, "No activity yet"
    assert_nil sidebar.at_css("ol")
  end

  should "link to older and newer pages" do
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      25.times { |i| structure.rename_unit(@org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
    end

    first = render_sidebar(@org[:platform]).css("nav[aria-label='Activity pages'] a").map(&:text)
    second = render_sidebar(@org[:platform], page: 2).css("nav[aria-label='Activity pages'] a").map(&:text)

    assert_equal [ [ "Older" ], [ "Newer" ] ], [ first, second ]
  end

  context "with a reporting-line change above an owner" do
    setup do
      travel 1.hour
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:checkout], @org[:brook].id, effective_on: "2026-01-05")
        handler.apply_facts(@org[:brook].id, provider: "espalia", effective_on: "2026-01-05", manager_id: @org[:ezra].id)
        handler.apply_facts(@org[:brook].id, provider: "espalia", effective_on: "2026-03-01", manager_id: @org[:ada].id)
      end
    end

    should "name whose line changed and who supplied it, with the reason it can't change back here" do
      row = render_sidebar(@org[:payments]).at_css("ol > li")

      assert_equal "Brook Tamsin's reporting line changed, so who may change this structure changed", row.at_css("p").text
      assert_match(/\AEspalia · took effect 1 Mar, learned/, row.css("p")[1].text)
      assert_nil row.at_css("form")
      assert_includes row.text, "Can't change back: This follows a reporting line. Change the reporting line itself"
    end

    should "say only that who may change it changed, for an owner who isn't an editor" do
      owner = as_tenant { create(:tenant_user, tenant: @tenant, person: @org[:brook]) }
      row = render_sidebar(@org[:payments], as: owner).at_css("ol > li")

      assert_equal "Who may change this structure changed", row.at_css("p").text
      assert_match(/\ATook effect 1 Mar, learned/, row.css("p")[1].text)
      assert_no_match(/Brook|Espalia/, row.text)
      assert_nil row.at_css("form")
    end
  end

  should "say when reporting-line changes couldn't be loaded, and still list the unit's own changes" do
    html = with_slow_reporting_lines { render_sidebar(@org[:platform]) }

    assert_includes html.text, Views::Tenant::OrgGraph::ActivitySidebar::LINES_UNAVAILABLE
    assert_equal 3, html.css("ol > li").size
  end

  should "offer no older page when reporting-line changes couldn't be loaded" do
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      25.times { |i| structure.rename_unit(@org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
    end

    html = with_slow_reporting_lines { render_sidebar(@org[:platform]) }

    assert_equal 25, html.css("ol > li").size
    assert_not_includes html.css("a").map(&:text), "Older"
  end

  should "show no entries on a later page when reporting-line changes couldn't be loaded, only a way back to the first" do
    html = with_slow_reporting_lines { render_sidebar(@org[:platform], page: 2) }

    assert_includes html.text, Views::Tenant::OrgGraph::ActivitySidebar::PAGE_UNAVAILABLE
    assert_not_includes html.text, Views::Tenant::OrgGraph::ActivitySidebar::LINES_UNAVAILABLE
    assert_empty html.css("ol > li")
    assert_nil html.at_css("nav[aria-label='Activity pages']")
    back = html.css("a").find { it.text == "Go back to the first page" }
    assert_includes back["href"], "activity_page=1"
  end

  should "not claim a unit has no activity when reporting-line changes couldn't be loaded" do
    as_tenant { OrgUnitActivity.where(unit_id: @org[:platform]).delete_all }

    html = with_slow_reporting_lines { render_sidebar(@org[:platform]) }

    assert_includes html.text, "No stored activity on this page"
    assert_not_includes html.text, "No activity yet"
  end
end
