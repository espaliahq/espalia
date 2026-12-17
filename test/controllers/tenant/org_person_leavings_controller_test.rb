# frozen_string_literal: true

require "test_helper"

# Marking someone as left, or back, from the person drawer ([#700](https://github.com/espaliahq/espalia/issues/700)).
class Tenant::OrgPersonLeavingsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                    person: create(:person, tenant: @tenant, name: "Gil Ostrom"))
    end
  end

  def page = Nokogiri::HTML5(response.body)

  def control = page.at_css("aside#org-graph-drawer #org-person-status")

  context "an admin" do
    setup { sign_in @admin_user }

    should "mark someone as left on the date they choose, then as returned" do
      get tenant_org_person_path(@org[:brook])
      assert_equal "Mark as left…", control.at_css("summary").text.strip
      assert_equal @tenant.today.iso8601, control.at_css("input#org-person-left-on")["max"]
      assert_includes control.text, "Correcting the leaving date later moves when they left their teams to match, as far as each " \
                                     "team's own dates allow. A team end someone set or changed by hand stays."

      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 2).iso8601 }
      assert_redirected_to tenant_org_person_path(@org[:brook])
      assert_equal "Marked Brook Tamsin as left on #{I18n.l(@tenant.today - 2, format: '%-d %b %Y')}.", flash[:notice]
      assert_equal "inactive", @org[:brook].reload.status

      follow_redirect!
      assert_equal "Mark as returned…", control.at_css("summary").text.strip
      assert_equal [ (@tenant.today - 2).iso8601, @tenant.today.iso8601 ],
                   control.at_css("input#org-person-returned-on").then { [ it["min"], it["max"] ] }

      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: @tenant.today.iso8601 }
      assert_response :see_other
      assert_equal "active", @org[:brook].reload.status
    end

    should "offer the form for the status the Org Graph holds when people.status disagrees" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 2).iso8601 }
      @org[:brook].update_column(:status, "active")
      assert_equal "active", @org[:brook].reload.status

      get tenant_org_person_path(@org[:brook])
      assert_equal "Mark as returned…", control.at_css("summary").text.strip
    end

    should "say nothing changed when the leaving date they choose is the one held" do
      on = (@tenant.today - 2).iso8601
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: on }
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: on }

      assert_equal "Brook Tamsin was already marked as left on #{I18n.l(@tenant.today - 2, format: '%-d %b %Y')}; nothing changed.", flash[:notice]
      assert_equal "inactive", @org[:brook].reload.status
    end

    should "say a return on the leaving date is recorded for the next day" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: @tenant.today.iso8601 }
      get tenant_org_person_path(@org[:brook])
      assert_includes control.text, "A return on their leaving date is recorded for the next day"

      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: @tenant.today.iso8601 }

      assert_equal "Marked Brook Tamsin as returned on #{I18n.l(@tenant.today + 1, format: '%-d %b %Y')}.", flash[:notice]
      assert_equal "active", @org[:brook].reload.status
    end

    should "come back to the drawer with the reason a leaving is refused" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today + 1).iso8601 }

      follow_redirect!
      assert_match(/A leaving date can't be after today/, page.at_css("#org-person-alert").text)
      assert_equal "active", @org[:brook].reload.status
    end

    should "refuse a date sent as a hash or a list, in plain words" do
      [ { day: @tenant.today.iso8601 }, [ @tenant.today.iso8601 ] ].each do |left_on|
        post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: }

        follow_redirect!
        assert_match(/Give one date, like/, page.at_css("#org-person-alert").text, left_on.inspect)
        assert_equal "active", @org[:brook].reload.status, left_on.inspect
        assert_not OrgLeaver.unscoped.exists?(person_id: @org[:brook].id), left_on.inspect
      end
    end

    should "refuse an empty list, an empty hash or false sent as the date, rather than taking today" do
      [ [], {}, false ].each do |left_on|
        post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: }, as: :json

        follow_redirect!
        assert_match(/Give one date, like/, page.at_css("#org-person-alert").text, left_on.inspect)
        assert_equal "active", @org[:brook].reload.status, left_on.inspect
      end

      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 1).iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: [] }, as: :json

      follow_redirect!
      assert_match(/Give one date, like/, page.at_css("#org-person-alert").text)
      assert_equal "inactive", @org[:brook].reload.status
    end

    should "say that a hire who hasn't started yet is marked as left before starting" do
      hire = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, name: "Ivo Rask").tap do |person|
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                  .record_person(person.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                            employment_status: "pending", started_on: (Date.current + 14).iso8601)
        end
      end

      get tenant_org_person_path(hire)
      assert_match "Ivo Rask hasn't started yet, so this marks them as left before starting.", control.text
      get tenant_org_person_path(@org[:brook])
      assert_no_match "hasn't started yet", control.text

      post tenant_org_person_leaving_path(hire), params: { left_on: @tenant.today.iso8601 }
      assert_equal "inactive", hire.reload.status
    end

    should "offer no return for a hire who left before starting, and refuse a forged one" do
      hire = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, name: "Ivo Rask").tap do |person|
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                  .record_person(person.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                            employment_status: "pending", started_on: (Date.current + 14).iso8601)
        end
      end
      post tenant_org_person_leaving_path(hire), params: { left_on: @tenant.today.iso8601 }

      follow_redirect!
      assert_nil control

      delete tenant_org_person_leaving_path(hire), params: { returned_on: @tenant.today.iso8601 }
      follow_redirect!
      assert_equal "They left before starting; record them again as a hire", page.at_css("#org-person-alert").text.strip
      assert_equal "inactive", hire.reload.status
    end

    should "offer no return for someone who left before the Org Graph recorded them, and refuse a forged one" do
      gone = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, name: "Hal Verne", status: "inactive") }

      get tenant_org_person_path(gone)
      assert_response :success
      assert_nil control

      delete tenant_org_person_leaving_path(gone), params: { returned_on: @tenant.today.iso8601 }
      follow_redirect!
      assert_equal "Their leaving isn't held in the Org Graph, so it can't be undone here", page.at_css("#org-person-alert").text.strip
      assert_equal "inactive", gone.reload.status
    end

    should "offer no control for someone an HRIS carries but the Org Graph hasn't recorded, and refuse a forged post" do
      carried = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, name: "Ina Moor", external_id: "bob-ina", hris_source: "hibob")
      end

      get tenant_org_person_path(carried)
      assert_response :success
      assert_nil control

      post tenant_org_person_leaving_path(carried), params: { left_on: @tenant.today.iso8601 }
      follow_redirect!
      assert_equal "They aren't in the Org Graph yet; their next sync records them", page.at_css("#org-person-alert").text.strip
      assert_equal "active", carried.reload.status
    end

    should "offer no control for themselves, for someone an HRIS holds, or before the Org Graph holds people" do
      get tenant_org_person_path(@admin.person)
      assert_nil control

      ActsAsTenant.with_tenant(@tenant) do
        @org[:brook].update_columns(external_id: "bob-brook", hris_source: "hibob")
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_fact_provider("employment_status", "hibob", effective_on: Date.current)
      end
      get tenant_org_person_path(@org[:brook])
      assert_nil control
      get tenant_org_person_path(@org[:cyril])
      assert control

      @tenant.update_columns(org_graph_people_projected_at: nil)
      get tenant_org_person_path(@org[:cyril])
      assert_nil control
    end
  end

  context "someone with admin access" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @other_admin = create(:tenant_user, tenant: @tenant, role: :admin,
                                            person: create(:person, tenant: @tenant, name: "Ola Brant"))
        @editor = create(:tenant_user, tenant: @tenant, org_graph_editor: true, person: create(:person, tenant: @tenant))
      end
    end

    should "offer an admin the control" do
      sign_in @admin_user
      get tenant_org_person_path(@other_admin.person)

      assert_equal "Mark as left…", control.at_css("summary").text.strip
    end

    should "offer an editor no control, and refuse a forged post with the reason, while they can still mark others" do
      sign_in @editor.user
      get tenant_org_person_path(@other_admin.person)
      assert_nil control

      post tenant_org_person_leaving_path(@other_admin.person), params: { left_on: @tenant.today.iso8601 }
      follow_redirect!
      assert_equal "Only a tenant admin can mark someone with admin access as left or returned",
                   page.at_css("#org-person-alert").text.strip
      assert_equal "active", @other_admin.person.reload.status

      get tenant_org_person_path(@org[:brook])
      assert control
    end
  end

  context "a unit owner and a manager who are neither admin nor editor" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        owner = create(:person, tenant: @tenant)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:platform], owner.id, effective_on: Date.current)
        @owner = create(:tenant_user, tenant: @tenant, person: owner)
        manager = create(:person, tenant: @tenant)
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .change_manager(@org[:brook].id, manager.id, provider: "espalia", effective_on: Date.current)
        @org[:brook].update_columns(manager_id: manager.id)
        @manager = create(:tenant_user, tenant: @tenant, person: manager)
      end
    end

    should "see no control, and be refused a forged post alike for a real id and an unknown one" do
      [ @owner, @manager ].each do |actor|
        sign_in actor.user
        get tenant_org_person_path(@org[:brook])
        assert_nil control, "no control for #{actor.person.name}"

        responses = [ @org[:brook].id, SecureRandom.uuid_v7 ].flat_map do |id|
          post tenant_org_person_leaving_path(id), params: { left_on: @tenant.today.iso8601 }
          left = [ response.status, response.location, flash[:alert] ]
          delete tenant_org_person_leaving_path(id), params: { returned_on: @tenant.today.iso8601 }
          [ left, [ response.status, response.location, flash[:alert] ] ]
        end
        assert_equal 1, responses.uniq.size, responses.inspect
        assert_equal "You are not authorized to perform this action.", responses.first.last
        sign_out actor.user
      end

      assert_equal "active", @org[:brook].reload.status
    end
  end
end
