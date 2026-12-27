# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# The leaving page ([#1118](https://github.com/espaliahq/espalia/issues/1118)) reads no units, so an admin or
# editor can mark someone as left while a structure rebuild holds the drawer.
# It opens to the same people the drawer's form does, and no one else.
class Tenant::OrgPersonLeavingPageControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture
  include RebuildLock

  REBUILDING = ProjectionVersion::Rebuilding.new.message
  REFUSED = "You are not authorized to perform this action."

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin, person: create(:person, tenant: @tenant))
      @editor = create(:tenant_user, tenant: @tenant, org_graph_editor: true, person: create(:person, tenant: @tenant)).user
      owner = create(:person, tenant: @tenant)
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:platform], owner.id, effective_on: Date.current)
      @owner = create(:tenant_user, tenant: @tenant, person: owner).user
      manager = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .change_manager(@org[:brook].id, manager.id, provider: "espalia", effective_on: Date.current)
      @org[:brook].update_columns(manager_id: manager.id)
      @manager = create(:tenant_user, tenant: @tenant, person: manager).user
    end
  end

  def page = Nokogiri::HTML5(response.body)

  def brook_page = new_tenant_org_person_leaving_path(@org[:brook])

  def left_on = (@tenant.today - 2)

  def day(date) = I18n.l(date, format: "%-d %b %Y")

  def mark_left(person = @org[:brook])
    post tenant_org_person_leaving_path(person), params: { left_on: left_on.iso8601, from: "leaving" }
  end

  should "let an admin and an editor mark someone as left during a structure rebuild" do
    { @admin_user => :brook, @editor => :ezra }.each do |user, key|
      person = @org[key]
      sign_in user
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
        get new_tenant_org_person_leaving_path(person)
        assert_response :ok
        assert_equal "Mark #{person.name} as left", page.at_css("button[type=submit]").text.strip
        assert_equal @tenant.today.iso8601, page.at_css("input#org-person-left-on")["max"]
        assert_includes page.text, "#{person.name} loses access to Espalia at once and leaves their teams and cycles."

        mark_left(person)
        assert_redirected_to new_tenant_org_person_leaving_path(person)
        assert_equal "Marked #{person.name} as left on #{day(left_on)}.", flash[:notice]

        follow_redirect!
        assert_includes page.text, "#{person.name} is marked as left on #{day(left_on)}."
        assert_nil page.at_css("input#org-person-left-on")
      end
      assert_equal "inactive", person.reload.status
      sign_out user
    end
  end

  should "say on the page why a leaving was refused" do
    sign_in @admin_user
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: "not-a-date", from: "leaving" }
      assert_redirected_to new_tenant_org_person_leaving_path(@org[:brook])
      reason = flash[:drawer_alert]
      assert_predicate reason, :present?

      follow_redirect!
      assert_equal reason, page.at_css("#org-person-leaving-alert").text.strip
      assert page.at_css("input#org-person-left-on")
    end
    assert_equal "active", @org[:brook].reload.status
  end

  should "show the page outside a rebuild, with nothing from the units" do
    sign_in @admin_user
    get brook_page

    assert_response :ok
    assert_nil page.at_css("aside#org-graph-drawer")
    [ "Platform", "Checkout", "Tech lead" ].each { refute_includes page.text, it }
  end

  should "refuse a unit owner and a manager alike for a real id and an unknown one" do
    [ @owner, @manager ].each do |user|
      sign_in user
      responses = [ @org[:brook].id, SecureRandom.uuid_v7 ].map do |id|
        get new_tenant_org_person_leaving_path(id)
        [ response.status, response.location, flash[:alert] ]
      end
      assert_equal 1, responses.uniq.size, responses.inspect
      assert_equal REFUSED, responses.first.last
      sign_out user
    end
  end

  should "refuse an admin alike for an unknown id, a forgotten person and someone whose status an HRIS holds" do
    sign_in @admin_user
    ActsAsTenant.with_tenant(@tenant) do
      @forgotten = create(:person, tenant: @tenant)
      @forgotten.update_columns(forgotten_at: Time.current, name: "Former member", email: nil)
      @hris = create(:person, tenant: @tenant, external_id: "hris-1")
    end

    responses = [ SecureRandom.uuid_v7, @forgotten.id, @hris.id ].map do |id|
      get new_tenant_org_person_leaving_path(id)
      [ response.status, response.location, flash[:alert] ]
    end
    assert_equal 1, responses.uniq.size, responses.inspect
    assert_equal REFUSED, responses.first.last
  end

  should "send an admin or editor from the drawer to the page during a rebuild, keeping its message" do
    [ @admin_user, @editor ].each do |user|
      sign_in user
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) { get tenant_org_person_path(@org[:brook]) }

      assert_redirected_to brook_page
      assert_equal REBUILDING, flash[:alert]
      sign_out user
    end
  end

  should "give everyone else the drawer's rebuild refusal, and an admin it for someone they can't mark" do
    [ @owner, @manager ].each do |user|
      sign_in user
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) { get tenant_org_person_path(@org[:brook]) }

      assert_redirected_to root_path
      assert_equal REBUILDING, flash[:alert]
      sign_out user
    end

    sign_in @admin_user
    mark_left
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) { get tenant_org_person_path(@org[:brook]) }
    assert_redirected_to root_path
    assert_equal REBUILDING, flash[:alert]
  end

  should "show the leaving it recorded for a hire who left before starting, with no return offered" do
    hire = ActsAsTenant.with_tenant(@tenant) do
      create(:person, tenant: @tenant, name: "Ivo Rask").tap do |person|
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .record_person(person.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                          employment_status: "pending", started_on: (Date.current + 14).iso8601)
      end
    end
    sign_in @admin_user

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      post tenant_org_person_leaving_path(hire), params: { left_on: @tenant.today.iso8601, from: "leaving" }
      follow_redirect!
    end

    assert_response :ok
    assert_includes page.text, "Ivo Rask is marked as left on #{day(@tenant.today)}."
    assert_includes page.text, "They left before starting, so they can't be marked as returned."
    assert_not_includes page.text, "open them in the Units view"
    assert_nil page.at_css("button[type=submit]")
  end

  should "not send anyone to the page for a refusal other than a rebuild" do
    sign_in @owner
    get tenant_org_person_path(@org[:ezra])

    assert_redirected_to root_path
    assert_equal REFUSED, flash[:alert]
  end
end
