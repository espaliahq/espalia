# frozen_string_literal: true

require "test_helper"

# Correcting a return date and a start date from the person drawer ([#1035](https://github.com/espaliahq/espalia/issues/1035)).
class Tenant::OrgPersonCorrectionsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture
  include OlderOrgGraphStreams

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

  def return_control = page.at_css("aside#org-graph-drawer #org-person-return")

  def start_control = page.at_css("aside#org-graph-drawer #org-person-start")

  def held = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_person(@org[:brook].id) }

  def fmt(date) = I18n.l(date, format: "%-d %b %Y")

  # The dates the drawer reads back to the server, as it would show them now.
  def read_of(who)
    person = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_person(who.try(:id) || who) }
    { current_returned_on: person.returned_on&.iso8601.to_s, current_started_on: person.recorded_start&.iso8601.to_s }
  end

  context "an admin" do
    setup { sign_in @admin_user }

    should "offer no return correction for a sync's return that cancelled a leaving still ahead, and refuse one" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 10).iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: (@tenant.today - 5).iso8601 }
      ActsAsTenant.with_tenant(@tenant) do
        append_leaving_only_older_streams_hold(@org[:brook].id, effective_on: @tenant.today + 20)
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .sync_person(@org[:brook].id, provider: "espalia", effective_on: @tenant.today.iso8601, employment_status: "employed")
      end

      get tenant_org_person_path(@org[:brook])
      assert_nil return_control

      patch tenant_org_person_return_path(@org[:brook]), params: { **read_of(@org[:brook]), returned_on: (@tenant.today - 3).iso8601 }
      assert_equal @tenant.today, held.returned_on
    end

    should "offer no return correction until someone has come back, then move it" do
      get tenant_org_person_path(@org[:brook])
      assert_nil return_control

      left_on = @tenant.today - 10
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: left_on.iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: (@tenant.today - 5).iso8601 }

      get tenant_org_person_path(@org[:brook])
      assert_equal "Correct the return date…", return_control.at_css("summary").text.strip
      assert_equal [ left_on.iso8601, (@tenant.today - 5).iso8601, @tenant.today.iso8601 ],
                   return_control.at_css("input#org-person-corrected-return").then { [ it["min"], it["value"], it["max"] ] }
      assert_nil start_control, "History reads no start for someone back on a return"

      patch tenant_org_person_return_path(@org[:brook]), params: { **read_of(@org[:brook]), returned_on: (@tenant.today - 3).iso8601 }
      assert_response :see_other
      assert_equal "Moved Brook Tamsin's return to #{fmt(@tenant.today - 3)}.", flash[:notice]
      assert_equal @tenant.today - 3, held.returned_on

      patch tenant_org_person_return_path(@org[:brook]), params: { **read_of(@org[:brook]), returned_on: (@tenant.today - 3).iso8601 }
      assert_equal "Brook Tamsin's return was already #{fmt(@tenant.today - 3)}; nothing changed.", flash[:notice]
    end

    should "say a rehire's start moved with their return" do
      rehire = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, name: "Iris Vale", hris_source: "hibob", external_id: "hb-iris").tap do |person|
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: (@tenant.today - 400).iso8601)
          handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          sync = ->(on, status, **dates) { handler.sync_person(person.id, provider: "hibob", effective_on: on.iso8601, employment_status: status, **dates) }
          sync.(@tenant.today - 400, "employed", started_on: (@tenant.today - 400).iso8601)
          sync.(@tenant.today - 30, "left", started_on: (@tenant.today - 400).iso8601, left_on: (@tenant.today - 30).iso8601)
          sync.(@tenant.today - 10, "employed", started_on: (@tenant.today - 10).iso8601)
          structure.set_fact_provider("employment_status", "espalia", effective_on: (@tenant.today - 9).iso8601)
        end
      end

      patch tenant_org_person_return_path(rehire), params: { **read_of(rehire), returned_on: (@tenant.today - 5).iso8601 }
      assert_equal "Moved Iris Vale's return to #{fmt(@tenant.today - 5)}. Their start date moved with it, to #{fmt(@tenant.today - 5)}.",
                   flash[:notice]
    end

    should "offer a return recorded for tomorrow as a value the form accepts, and keep it" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: @tenant.today.iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: @tenant.today.iso8601 }

      get tenant_org_person_path(@org[:brook])
      tomorrow = (@tenant.today + 1).iso8601
      assert_equal [ tomorrow, tomorrow ], return_control.at_css("input#org-person-corrected-return").then { [ it["value"], it["max"] ] }

      patch tenant_org_person_return_path(@org[:brook]), params: { **read_of(@org[:brook]), returned_on: tomorrow }
      assert_equal "Brook Tamsin's return was already #{fmt(@tenant.today + 1)}; nothing changed.", flash[:notice]
    end

    should "come back to the drawer with the reason a return correction is refused" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 10).iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: (@tenant.today - 5).iso8601 }

      patch tenant_org_person_return_path(@org[:brook]), params: { **read_of(@org[:brook]), returned_on: (@tenant.today - 20).iso8601 }
      follow_redirect!
      assert_equal "They left on #{(@tenant.today - 10).iso8601}, the earliest return date", page.at_css("#org-person-alert").text.strip
    end

    should "send back the dates the drawer showed, and refuse a correction once they have changed" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 10).iso8601 }
      delete tenant_org_person_leaving_path(@org[:brook]), params: { returned_on: (@tenant.today - 5).iso8601 }
      get tenant_org_person_path(@org[:brook])
      assert_equal (@tenant.today - 5).iso8601, return_control.at_css("input[type=hidden][name=current_returned_on]")["value"]

      patch tenant_org_person_return_path(@org[:brook]), params: { returned_on: (@tenant.today - 4).iso8601,
                                                                   current_returned_on: (@tenant.today - 5).iso8601 }
      patch tenant_org_person_return_path(@org[:brook]), params: { returned_on: (@tenant.today - 3).iso8601,
                                                                   current_returned_on: (@tenant.today - 5).iso8601 }
      follow_redirect!
      assert_equal "Their return is now on #{(@tenant.today - 4).iso8601}; read it again before correcting it",
                   page.at_css("#org-person-alert").text.strip
      assert_equal @tenant.today - 4, held.returned_on
    end

    should "correct a start date, and say when nothing changed" do
      get tenant_org_person_path(@org[:brook])
      assert_equal "Correct the start date…", start_control.at_css("summary").text.strip
      assert_equal [ "2026-01-05", @tenant.today.iso8601 ],
                   start_control.at_css("input#org-person-started-on").then { [ it["value"], it["max"] ] }
      assert_equal "", start_control.at_css("input[type=hidden][name=current_started_on]")["value"], "no start date is held yet"

      patch tenant_org_person_start_date_path(@org[:brook]), params: { **read_of(@org[:brook]), started_on: "2025-03-03" }
      assert_response :see_other
      assert_equal "Changed Brook Tamsin's start date to 3 Mar 2025.", flash[:notice]
      assert_equal Date.new(2025, 3, 3), held.recorded_start

      patch tenant_org_person_start_date_path(@org[:brook]), params: { **read_of(@org[:brook]), started_on: "2025-03-03" }
      assert_equal "Brook Tamsin's start date was already 3 Mar 2025; nothing changed.", flash[:notice]
    end

    should "offer a hire yet to start their own start date, with no limit" do
      hire = ActsAsTenant.with_tenant(@tenant) do
        FactoryBot.create(:person, tenant: @tenant, name: "Iris Vale").tap do |person|
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .record_person(person.id, provider: "espalia", effective_on: @tenant.today.iso8601, employment_status: "pending",
                                      started_on: (@tenant.today + 20).iso8601)
        end
      end

      get tenant_org_person_path(hire)
      assert_equal [ (@tenant.today + 20).iso8601, nil ],
                   start_control.at_css("input#org-person-started-on").then { [ it["value"], it["max"] ] }
    end

    should "let a held start after today be sent back unchanged" do
      hire = ActsAsTenant.with_tenant(@tenant) do
        FactoryBot.create(:person, tenant: @tenant, name: "Iris Vale").tap do |person|
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .record_person(person.id, provider: "espalia", effective_on: @tenant.today.iso8601, employment_status: "employed",
                                      started_on: (@tenant.today + 5).iso8601)
        end
      end

      get tenant_org_person_path(hire)
      assert_equal [ (@tenant.today + 5).iso8601 ] * 2,
                   start_control.at_css("input#org-person-started-on").then { [ it["value"], it["max"] ] }

      patch tenant_org_person_start_date_path(hire), params: { **read_of(hire), started_on: (@tenant.today + 5).iso8601 }
      assert_match(/start date was already/, flash[:notice])
    end

    should "offer a leaver no start correction" do
      post tenant_org_person_leaving_path(@org[:brook]), params: { left_on: (@tenant.today - 10).iso8601 }

      get tenant_org_person_path(@org[:brook])
      assert_nil start_control
    end

    should "refuse a start date sent as a list, or after today, in plain words" do
      patch tenant_org_person_start_date_path(@org[:brook]), params: { **read_of(@org[:brook]), started_on: [ "2025-03-03" ] }
      follow_redirect!
      assert_match(/Give one date, like/, page.at_css("#org-person-alert").text)

      patch tenant_org_person_start_date_path(@org[:brook]), params: { **read_of(@org[:brook]), started_on: (@tenant.today + 1).iso8601 }
      follow_redirect!
      assert_match(/A start date can't be after today/, page.at_css("#org-person-alert").text)

      patch tenant_org_person_start_date_path(@org[:brook]), params: { **read_of(@org[:brook]), started_on: "" }
      follow_redirect!
      assert_match(/Give a date, like/, page.at_css("#org-person-alert").text)
    end

    should "offer neither correction for themselves" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .record_person(@admin.person.id, **PROVENANCE, employment_status: "employed")
      end
      get tenant_org_person_path(@org[:brook])
      assert start_control, "an admin is offered the correction for someone else"

      get tenant_org_person_path(@admin.person)
      assert_nil start_control
      assert_nil return_control
    end
  end

  context "a unit owner who is neither admin nor editor" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:platform], person.id, effective_on: Date.current)
        @owner = create(:tenant_user, tenant: @tenant, person:)
      end
      sign_in @owner.user
    end

    should "see no correction, and be refused a forged one alike for a real id and an unknown one" do
      get tenant_org_person_path(@org[:brook])
      assert_nil start_control

      responses = [ @org[:brook].id, SecureRandom.uuid_v7 ].flat_map do |id|
        patch tenant_org_person_start_date_path(id), params: { **read_of(id), started_on: "2025-03-03" }
        started = [ response.status, response.location, flash[:alert] ]
        patch tenant_org_person_return_path(id), params: { **read_of(id), returned_on: @tenant.today.iso8601 }
        [ started, [ response.status, response.location, flash[:alert] ] ]
      end
      assert_equal 1, responses.uniq.size, responses.inspect
      assert_equal "You are not authorized to perform this action.", responses.first.last
      assert_nil held.recorded_start
    end
  end
end
