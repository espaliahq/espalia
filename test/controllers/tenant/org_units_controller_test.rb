# frozen_string_literal: true

require "test_helper"

# The unit drawer (#124): Tenant::OrgUnitsController, OrgUnitOwnersController
# and OrgUnitMembersController.
class Tenant::OrgUnitsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user)
    @member_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
    end
  end

  def unit(key) = ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[key]) }

  def membership(person, key)
    ActsAsTenant.with_tenant(@tenant) { OrgMembership.find_by(person_id: @org[person].id, unit_id: @org[key]) }
  end

  # What OrgGraph::Authorization says when reach refuses a write.
  REFUSAL = /\AOnly a tenant admin|\AYou can change|\AYou need the right/

  def drawer = Nokogiri::HTML5(response.body).at_css("aside#org-graph-drawer")

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    context "with a unit the HRIS sync left out of a structure" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          create(:hris_sync_issue, tenant: @tenant, unit_id: @org[:payments], parent_id: @org[:checkout],
                                   structure_unit_id: @org[:engineering])
        end
      end

      should "say why in that unit's drawer, with a link to the HRIS page" do
        get edit_tenant_org_unit_path(@org[:payments])

        section = drawer.at_css("#org-unit-sync-issues")
        assert_includes section.text, "under Checkout, inside Engineering's own structure"
        assert section.at_css("a[href='#{tenant_integration_path('hris', anchor: 'sync-issues')}']")
      end

      should "say nothing of it in another unit's drawer" do
        get edit_tenant_org_unit_path(@org[:checkout])

        assert_nil drawer.at_css("#org-unit-sync-issues")
      end

      should "say nothing of it to a viewer who may open the drawer but not the HRIS page" do
        IntegrationsPolicy.alias_method :real_show?, :show?
        IntegrationsPolicy.define_method(:show?) { false }
        get edit_tenant_org_unit_path(@org[:payments])

        assert_nil drawer.at_css("#org-unit-sync-issues")
      ensure
        IntegrationsPolicy.alias_method :show?, :real_show?
        IntegrationsPolicy.remove_method :real_show?
      end
    end

    context "with a window picked" do
      setup { @window = { from: "2026-02-01", by: "learned" } }

      should "keep the Units view compared behind the drawer, and the window in its links and forms" do
        get edit_tenant_org_unit_path(@org[:checkout], **@window)

        page = Nokogiri::HTML5(response.body)
        assert_includes page.at_css("#org-graph-comparison").text, "What changed"
        assert_equal tenant_org_graph_path(unit: @org[:checkout], **@window), drawer.at_css("a[aria-label='Close']")["href"]
        assert drawer.at_css("a[href='#{tenant_org_person_path(@org[:brook], unit: @org[:checkout], back: "edit", **@window)}']")
        drawer.css("form[method='post']").each do |form|
          assert_equal @window.values, @window.keys.map { form.at_css("input[name='#{it}']")&.[]("value") }, form["action"]
        end
      end

      should "keep the window when the unit is gone" do
        get edit_tenant_org_unit_path(SecureRandom.uuid, **@window)

        assert_redirected_to tenant_org_graph_path(**@window)
      end

      should "come back to the drawer with the window after a change" do
        patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" }, **@window }

        assert_redirected_to edit_tenant_org_unit_path(@org[:platform], **@window)
      end
    end

    should "open the drawer, a step and the search when the date or search isn't a plain value" do
      unit = @org[:checkout]
      [ { x: "y" }, [ "zz.9" ] ].each do |value|
        [ edit_tenant_org_unit_path(unit), new_tenant_org_unit_merge_path(unit), candidates_tenant_org_unit_path(unit) ].each do |path|
          get path, params: { on: value, effective_on: value, q: value }

          assert_response :success
          assert_not_includes response.body, "zz.9"
        end
      end
    end

    should "refuse to add a member whose date or allocation isn't a plain value, and add no one" do
      unit = @org[:checkout]
      [ { x: "y" }, [ "zz.9" ] ].product(%i[effective_on allocation]).each do |value, key|
        post tenant_org_unit_members_path(unit), params: { person_ids: [ @org[:ezra].id ], key => value }

        assert_redirected_to edit_tenant_org_unit_path(unit)
        assert flash[:drawer_alert].present?, "#{key} #{value.inspect} was not refused"
        assert_not ActsAsTenant.with_tenant(@tenant) { OrgMembership.exists?(person_id: @org[:ezra].id, unit_id: unit) }
      end
    end

    should "open a unit's drawer over the Units view, with its details, owners and members" do
      get edit_tenant_org_unit_path(@org[:checkout])

      assert_response :success
      assert_equal "Checkout", Nokogiri::HTML5(response.body).at_css("#org-graph-unit").text
      assert_equal "Checkout", drawer.at_css("#org-graph-drawer-title").text
      assert_equal "Checkout", drawer.at_css("input#org-unit-name")["value"]
      assert_equal @org[:engineering], drawer.at_css("select#org-unit-parent option[selected]")["value"]
      parents = drawer.css("select#org-unit-parent option").map(&:text).map(&:strip)
      assert_not_includes parents, "Payments", "a unit can't move beneath its own sub-unit"
      brook = drawer.at_css("#org-unit-member-#{@org[:brook].id}")
      assert_includes brook.text, "Tech lead · 50%"
      assert_equal [ tenant_org_unit_member_path(@org[:checkout], @org[:brook].id) ] * 2,
                   brook.css("form").map { |form| form["action"] }, "a member's forms name the person by id"
      assert_equal Date.current.iso8601, drawer.at_css("input[name='effective_on']")["value"]
      assert_includes drawer.text, "No one owns this unit yet."
      assert_nil Nokogiri::HTML5(response.body).at_css("##{Views::Tenant::OrgGraph::ActivitySidebar::ID}"),
                 "the activity panel would sit under the drawer"
    end

    should "offer as parents only the units of a kind the unit's kind lists" do
      get edit_tenant_org_unit_path(@org[:platform])

      assert_equal [ "None (at the top)", "Engineering" ],
                   drawer.css("select#org-unit-parent option").map(&:text).map(&:strip)
      assert_not drawer.at_css("select#org-unit-parent").key?("required"), "None (at the top) stays a choice"
    end

    should "show an HRIS unit's name and parent as read-only, naming the provider" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .set_membership(@org[:ada].id, @org[:engineering], provider: "hibob", effective_on: "2026-01-05")
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .set_membership(@org[:ezra].id, @org[:engineering], provider: "espalia", effective_on: "2026-01-05")
      end

      get edit_tenant_org_unit_path(@org[:engineering])

      assert_nil drawer.at_css("input#org-unit-name")
      assert_nil drawer.at_css("select#org-unit-parent")
      assert_includes drawer.text, "From HiBob: change its name and parent there."
      hris_row = drawer.at_css("#org-unit-member-#{@org[:ada].id}")
      assert_includes hris_row.text, "From HiBob"
      assert_nil hris_row.at_css("form")
      assert drawer.at_css("#org-unit-member-#{@org[:ezra].id} button[aria-label='Remove Ezra Pell from Engineering']")
      assert drawer.at_css("form[action='#{tenant_org_unit_owners_path(@org[:engineering])}']"), "owners stay editable"
    end

    should "send a retired unit back to the Units view" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .retire_unit(@org[:payments], effective_on: "2026-02-01")
      end

      get edit_tenant_org_unit_path(@org[:payments])

      assert_redirected_to tenant_org_graph_path
      assert_equal "That unit isn't in the Org Graph.", flash[:alert]
    end

    context "when the drawer's date changes (#1165)" do
      setup { @frame = { "Turbo-Frame" => Views::Tenant::OrgGraph::UnitDrawer::MOVE_FRAME_ID } }

      should "reload the parent for a viewer who may move the unit (#1174)" do
        get edit_tenant_org_unit_path(@org[:platform])

        frame = drawer.at_css("turbo-frame##{@frame['Turbo-Frame']}")
        assert_equal "frame", frame["data-effective-date-target"]
        assert_equal edit_tenant_org_unit_path(@org[:platform]), frame["data-url"]
      end

      should "answer for a unit whose parent can't change here with its parent, read-only" do
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                  .set_membership(@org[:ada].id, @org[:engineering], provider: "hibob", effective_on: "2026-01-05")
        end

        get edit_tenant_org_unit_path(@org[:engineering], on: "2026-02-01"), headers: @frame

        frame = Nokogiri::HTML(response.body).at_css("turbo-frame##{@frame['Turbo-Frame']}")
        assert frame, "the frame is drawn, so Turbo has content to swap in"
        assert_nil frame.at_css("select")
        assert_includes frame.text, "Parent"
      end

      should "keep a pick of the top, whose value is empty" do
        get edit_tenant_org_unit_path(@org[:platform], on: "2026-02-01", chosen: "top"), headers: @frame

        selected = Nokogiri::HTML(response.body).css("select#org-unit-parent option[selected]")
        assert_equal [ "None (at the top)" ], selected.map(&:text)
      end

      should "answer for a unit that has gone with a way back to the Units page" do
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                           .retire_unit(@org[:payments], effective_on: "2026-02-01")
        end

        get edit_tenant_org_unit_path(@org[:payments], on: "2026-02-01"), headers: @frame

        assert_response :success
        frame = Nokogiri::HTML(response.body).at_css("turbo-frame##{@frame['Turbo-Frame']}")
        assert_includes frame.text, "That unit isn't in the Org Graph."
        assert frame.at_css("a[data-turbo-frame='_top']", text: "Reload")
      end
    end

    should "rename a unit from the chosen date and keep that date for the next change" do
      patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" }, effective_on: "2026-11-01" }

      assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: "2026-11-01")
      assert_equal "Core", unit(:platform).name
      follow_redirect!
      assert_equal "2026-11-01", drawer.at_css("input#org-unit-effective-on")["value"]
    end

    should "keep UTC's date for the next change when the tenant is already a day ahead" do
      @tenant.update!(time_zone: "Australia/Sydney")
      travel_to Time.utc(2026, 11, 18, 20) do
        patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" }, effective_on: "2026-11-18" }

        assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: "2026-11-18")
      end
    end

    should "move a unit to the root when no parent is chosen" do
      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: "" } }

      assert_redirected_to edit_tenant_org_unit_path(@org[:payments])
      assert_nil unit(:payments).parent_id
    end

    should "bring the type rules' refusal of a move back to the drawer and move nothing" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_kind_parents(@org[:squad], parent_ids: [ @org[:team] ], top: false, effective_on: "2026-01-05")
      end
      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: @org[:engineering] } }

      follow_redirect!
      assert_equal "Squad can't sit under Department", drawer.at_css("#org-unit-alert").text.strip
      assert_equal @org[:checkout], unit(:payments).parent_id
    end

    context "changing a unit's type" do
      should "offer only the types that fit where the unit sits and above its sub-units" do
        get edit_tenant_org_unit_path(@org[:platform])
        assert_equal %w[Team Squad], drawer.css("select#org-unit-type option").map(&:text)

        get edit_tenant_org_unit_path(@org[:checkout])
        assert_nil drawer.at_css("select#org-unit-type")
        assert_includes drawer.text, "Unit type"
      end

      should "change it from the chosen date" do
        patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { level_id: @org[:squad] }, effective_on: "2026-02-01" }

        assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: "2026-02-01")
        assert_equal "Type changed.", flash[:notice]
        assert_equal @org[:squad], unit(:platform).level_id
      end

      should "bring a refusal back to the drawer and change nothing" do
        patch tenant_org_unit_path(@org[:checkout]), params: { org_unit: { level_id: @org[:squad] } }

        follow_redirect!
        assert_equal "Checkout can't change to Squad, as these wouldn't fit: Payments (Squad) under Checkout",
                     drawer.at_css("#org-unit-alert").text.strip
        assert_equal @org[:team], unit(:checkout).level_id
      end
    end

    should "bring a guard's refusal back to the drawer and change nothing" do
      patch tenant_org_unit_path(@org[:engineering]), params: { org_unit: { name: "Eng" } }

      assert_redirected_to edit_tenant_org_unit_path(@org[:engineering])
      assert_equal "Engineering", unit(:engineering).name
      follow_redirect!
      assert_equal "HiBob supplies Engineering; change it there", drawer.at_css("#org-unit-alert").text.strip
    end

    should "say who may make a change the command refuses" do
      refusal = OrgGraph::Authorization::Refused.new("Only a tenant admin, an Org Graph editor or an owner of Platform can change Platform")
      Operations::OrgGraph::RenameUnit.stub(:call, ->(**) { raise refusal }) do
        patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" } }
      end

      follow_redirect!
      assert_equal refusal.message, drawer.at_css("#org-unit-alert").text.strip
      assert_equal "Platform", unit(:platform).name
    end

    should "add and remove owners" do
      post tenant_org_unit_owners_path(@org[:platform]), params: { person_ids: [ @org[:ada].id, @org[:ezra].id ] }
      assert_redirected_to edit_tenant_org_unit_path(@org[:platform])
      assert_equal [ "Ada Quill", "Ezra Pell" ], unit(:platform).own_owners.order(:name).map(&:name)

      delete tenant_org_unit_owner_path(@org[:platform], @org[:ezra].id)
      assert_response :see_other
      assert_equal [ "Ada Quill" ], unit(:platform).own_owners.map(&:name)
    end

    should "ask for someone when no owner is chosen" do
      post tenant_org_unit_owners_path(@org[:platform])

      follow_redirect!
      assert_equal "Choose someone to own Platform.", drawer.at_css("#org-unit-alert").text.strip
    end

    should "add a member with a role and an allocation given as a percentage" do
      post tenant_org_unit_members_path(@org[:payments]),
           params: { person_ids: [ @org[:ezra].id ], role: "Analyst", allocation: "40" }

      assert_redirected_to edit_tenant_org_unit_path(@org[:payments])
      added = membership(:ezra, :payments)
      assert_equal "Analyst", added.role
      assert_in_delta 0.4, added.allocation
    end

    should "say how many were added when one of several is refused" do
      post tenant_org_unit_members_path(@org[:platform]), params: { person_ids: [ @org[:ezra].id, @org[:ada].id ] }

      assert membership(:ezra, :platform)
      follow_redirect!
      assert_equal "Saved 1 of 2. Ada Quill is already in Platform", drawer.at_css("#org-unit-alert").text.strip
    end

    should "refuse an allocation that isn't a number without placing anyone" do
      post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id ], allocation: "lots" }

      assert_nil membership(:ezra, :payments)
      follow_redirect!
      assert_includes drawer.at_css("#org-unit-alert").text, "Allocation must be a number"
    end

    should "move a member to another unit and remove one" do
      patch tenant_org_unit_member_path(@org[:checkout], @org[:cyril].id), params: { unit_id: @org[:payments] }
      assert_redirected_to edit_tenant_org_unit_path(@org[:checkout])
      assert_nil membership(:cyril, :checkout)
      assert membership(:cyril, :payments)

      delete tenant_org_unit_member_path(@org[:payments], @org[:dot].id)
      assert_response :see_other
      assert_nil membership(:dot, :payments)
    end

    should "offer only active people as candidates" do
      get candidates_tenant_org_unit_path(@org[:platform], frame: "owner-candidates", q: "e")

      assert_response :success
      frame = Nokogiri::HTML5(response.body).at_css("turbo-frame#owner-candidates")
      assert_includes frame.text, "Ezra Pell"
      assert_includes frame.text, "Analyst"
      assert_not_includes frame.text, "Faye Lumen"
    end

    should "show each member's role and allocation, and ask one of people added" do
      get edit_tenant_org_unit_path(@org[:checkout])

      assert_includes drawer.text, "Tech lead · 50%"
      assert_select "input[name='allocation']", count: 1
    end
  end

  context "as the owner of Payments, who is neither an admin nor an editor" do
    setup do
      @owner_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        owner = create(:person, tenant: @tenant, name: "Gale Orrin")
        create(:tenant_user, tenant: @tenant, user: @owner_user, person: owner, role: :member)
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.add_unit_owner(@org[:payments], owner.id, effective_on: "2026-01-01")
        structure.add_unit_owner(@org[:platform], @org[:ezra].id, effective_on: "2026-01-01")
      end
      sign_in @owner_user
    end

    should "find people by name and email, without their job titles" do
      get candidates_tenant_org_unit_path(@org[:payments], q: "e")

      frame = Nokogiri::HTML5(response.body).at_css("turbo-frame#member-candidates")
      assert_includes frame.text, "Ezra Pell"
      assert_not_includes frame.text, "Analyst"
      assert_not_includes frame.text, "Engineer"
    end

    should "show each member's role, but not their allocation" do
      get edit_tenant_org_unit_path(@org[:checkout])

      assert_includes drawer.text, "Tech lead"
      assert_not_includes drawer.text, "50%"
      get edit_tenant_org_unit_path(@org[:payments])
      assert_includes drawer.text, "Dot Fennick"
      assert_not_includes drawer.text, "100%"
    end

    should "add people to Payments without asking an allocation, and store none sent by hand" do
      get edit_tenant_org_unit_path(@org[:payments])
      assert_select "input[name='role']"
      assert_select "input[name='allocation']", count: 0

      post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id ], role: "Analyst", allocation: "50" }

      assert_nil flash[:drawer_alert]
      membership = ActsAsTenant.with_tenant(@tenant) { OrgMembership.find_by!(unit_id: @org[:payments], person_id: @org[:ezra].id) }
      assert_equal [ "Analyst", nil ], [ membership.role, membership.allocation ]
    end

    should "offer no form to retire, merge, split or move a unit out of reach" do
      steps = {
        new_tenant_org_unit_retirement_path(@org[:platform]) => tenant_org_unit_retirement_path(@org[:platform]),
        new_tenant_org_unit_merge_path(@org[:platform]) => tenant_org_unit_merge_path(@org[:platform]),
        new_tenant_org_unit_split_path(@org[:platform]) => tenant_org_unit_split_path(@org[:platform])
      }
      steps.each do |step, action|
        get step

        assert_response :success, step
        assert_select "form[action='#{action}']", { count: 0 }, step
        assert_select "#org-unit-step-blocked", { count: 1 }, step
      end
    end

    should "refuse the structure move step for a unit out of reach as it refuses a made-up one" do
      refusals = [ @org[:platform], SecureRandom.uuid_v7 ].map do |unit_id|
        get new_tenant_org_unit_structure_move_path(unit_id, parent_id: @org[:checkout])
        assert_redirected_to root_path
        [ flash[:alert], flash[:drawer_alert] ]
      end

      assert_equal 1, refusals.uniq.size
      get new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: @org[:platform])
      assert_response :success
    end

    should "send a move out of a structure to its step, which refuses it naming no structure (#510)" do
      sign_in @admin_user
      post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } }
      sign_in @owner_user
      events = Rails.configuration.event_store.read.count

      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: @org[:platform] } }

      assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: @org[:platform])
      follow_redirect!
      assert_includes drawer.text, "Payments can't move into another structure from here."
      assert_no_match(/Checkout's structure|organisation's structure/, drawer.text)
      assert_equal events, Rails.configuration.event_store.read.count
      assert_equal @org[:checkout], unit(:payments).parent_id
    end

    should "give a parent that isn't a UUID the move's own refusal" do
      sign_in @owner_user
      events = Rails.configuration.event_store.read.count

      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: "not-a-uuid" } }

      assert_redirected_to edit_tenant_org_unit_path(@org[:payments])
      assert_match(/must be a UUID/, flash[:drawer_alert])
      assert_equal events, Rails.configuration.event_store.read.count
      assert_equal @org[:checkout], unit(:payments).parent_id
    end

    should "send a move into another structure to its step when the parent id is in capitals" do
      sign_in @admin_user
      post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } }

      events = Rails.configuration.event_store.read.count

      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: @org[:platform].upcase } }

      assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: @org[:platform])
      assert_equal events, Rails.configuration.event_store.read.count
      follow_redirect!
      assert drawer.at_css("select[name^='conversion[']")
    end

    should "refuse a parent sent as a list as a bad request, writing nothing" do
      sign_in @owner_user
      events = Rails.configuration.event_store.read.count

      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: [ @org[:platform].upcase ] } }

      assert_response :bad_request
      assert_equal events, Rails.configuration.event_store.read.count
      assert_equal @org[:checkout], unit(:payments).parent_id
    end

    should "move a unit within its structure without the structure step (#510)" do
      ledger, till = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false, effective_on: "2026-01-01")
        { ledger => "Ledger", till => "Till" }.each do |id, name|
          structure.create_unit(id, name, level_id: @org[:squad], parent_id: @org[:payments], effective_on: "2026-01-01")
        end
      end

      patch tenant_org_unit_path(till), params: { org_unit: { parent_id: ledger } }

      assert_redirected_to edit_tenant_org_unit_path(till)
      assert_equal "Moved.", flash[:notice]
      assert_equal ledger, ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(till).parent_id }
    end

    should "change nothing outside Payments, through any write in the drawer" do
      sign_in @admin_user
      post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } }
      assert_redirected_to edit_tenant_org_structure_path(@org[:checkout])
      sign_in @owner_user
      writes = [
        -> { patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" } } },
        -> { patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { level_id: @org[:squad] } } },
        -> { patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { parent_id: @org[:checkout] } } },
        -> { patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: @org[:platform] } } },
        -> { post tenant_org_unit_owners_path(@org[:platform]), params: { person_ids: [ @org[:ada].id ] } },
        -> { delete tenant_org_unit_owner_path(@org[:platform], @org[:ezra].id) },
        -> { post tenant_org_unit_members_path(@org[:platform]), params: { person_ids: [ @org[:ezra].id ] } },
        -> { patch tenant_org_unit_member_path(@org[:checkout], @org[:cyril].id), params: { unit_id: @org[:payments] } },
        -> { delete tenant_org_unit_member_path(@org[:platform], @org[:ada].id) },
        -> { post tenant_org_unit_retirement_path(@org[:platform]) },
        -> { post tenant_org_unit_merge_path(@org[:platform]), params: { into_unit_id: @org[:checkout] } },
        -> { post tenant_org_unit_split_path(@org[:platform]), params: { names: %w[Core Edge], placements: { @org[:ada].id => "Core" } } },
        -> { post tenant_org_unit_structure_declaration_path(@org[:platform]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } } },
        -> { post tenant_org_unit_structure_withdrawal_path(@org[:checkout]), params: { conversion: { @org[:squad] => @org[:squad] } } },
        -> { post tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: @org[:checkout], conversion: { @org[:team] => @org[:squad] } } }
      ]
      events = -> { Rails.configuration.event_store.read.count }
      count = events.call

      writes.each_with_index do |write, index|
        write.call
        assert_response :redirect, "write #{index}"
        assert_match REFUSAL, flash[:drawer_alert] || flash[:alert], "write #{index}"
      end

      assert_equal count, events.call
      assert_equal %w[Checkout Engineering Payments Platform], ActsAsTenant.with_tenant(@tenant) { OrgUnit.live.order(:name).pluck(:name) }
      assert_equal @org[:checkout], unit(:payments).parent_id
      assert membership(:ada, :platform)
      assert membership(:cyril, :checkout)
      assert_nil membership(:ezra, :platform)
      assert_nil membership(:cyril, :payments)
    end
  end

  # Dot reports to Hale, who owns nothing and edits nothing (#632). Hale sees
  # every unit and places Dot, and only Dot.
  context "as Dot's manager, who is neither an admin nor an editor" do
    setup do
      @manager_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        manager = create(:person, tenant: @tenant, name: "Hale Brindle")
        create(:tenant_user, tenant: @tenant, user: @manager_user, person: manager, role: :member)
        @org[:dot].update!(manager:)
      end
      sign_in @manager_user
    end

    should "not reload the parent, shown read-only, when the drawer's date changes (#1174)" do
      get edit_tenant_org_unit_path(@org[:platform])

      frame = drawer.at_css("turbo-frame##{Views::Tenant::OrgGraph::UnitDrawer::MOVE_FRAME_ID}")
      assert_includes frame.text, "Parent"
      assert_nil frame["data-effective-date-target"]
    end

    should "open any unit's drawer, linking only their report and showing no allocation" do
      get edit_tenant_org_unit_path(@org[:checkout])
      assert_response :success
      assert_includes drawer.text, "Tech lead"
      assert_not_includes drawer.text, "50%"
      assert_select "#org-graph-drawer a[href^='#{tenant_org_person_path(@org[:brook])}']", count: 0

      get edit_tenant_org_unit_path(@org[:payments])
      assert_select "#org-graph-drawer a[href^='#{tenant_org_person_path(@org[:dot])}']", count: 1
      assert_not_includes drawer.text, "100%"
      assert_select "form[action='#{tenant_org_unit_member_path(@org[:payments], @org[:dot].id)}']", count: 2
    end

    should "find only their own reports as candidates" do
      get candidates_tenant_org_unit_path(@org[:platform], q: "e")

      frame = Nokogiri::HTML5(response.body).at_css("turbo-frame#member-candidates")
      assert_includes frame.text, "Dot Fennick"
      assert_not_includes frame.text, "Ezra Pell"
      assert_not_includes frame.text, "Engineer"
    end

    should "not offer a report who was forgotten" do
      ActsAsTenant.with_tenant(@tenant) do
        @org[:ezra].update!(manager: @org[:dot].manager)
        @org[:ezra].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      end

      get candidates_tenant_org_unit_path(@org[:platform], q: "former")

      assert_not_includes Nokogiri::HTML5(response.body).at_css("turbo-frame#member-candidates").text, Person::FORMER_MEMBER
    end

    should "offer no move or end for a report who has left, and refuse one" do
      ActsAsTenant.with_tenant(@tenant) do
        @org[:ezra].update!(manager: @org[:dot].manager)
        @org[:dot].update!(status: "inactive")
      end

      get edit_tenant_org_unit_path(@org[:payments])
      assert_select "form[action='#{tenant_org_unit_member_path(@org[:payments], @org[:dot].id)}']", count: 0

      delete tenant_org_unit_member_path(@org[:payments], @org[:dot].id)
      assert_redirected_to edit_tenant_org_unit_path(@org[:payments])
      assert_equal "Only a tenant admin, an Org Graph editor, that person's manager chain while they're active or an owner " \
                   "of Payments or a unit above it, or anyone above them in the reporting line can change this membership",
                   flash[:drawer_alert]
      assert ActsAsTenant.with_tenant(@tenant) { OrgMembership.exists?(person_id: @org[:dot].id, unit_id: @org[:payments]) }
    end

    should "refuse a leaver and an id that matches no one in the same words, for each change" do
      ActsAsTenant.with_tenant(@tenant) do
        @org[:ezra].update!(manager: @org[:dot].manager)
        @org[:dot].update!(status: "inactive")
      end
      member_path = ->(person_id) { tenant_org_unit_member_path(@org[:payments], person_id) }
      changes = {
        add: ->(person_id) { post tenant_org_unit_members_path(@org[:checkout]), params: { person_ids: [ person_id ] } },
        move: ->(person_id) { patch member_path.(person_id), params: { unit_id: @org[:checkout] } },
        remove: ->(person_id) { delete member_path.(person_id) }
      }

      changes.each do |change, send_it|
        alerts = [ @org[:dot].id, SecureRandom.uuid ].map do |person_id|
          send_it.(person_id)
          flash[:drawer_alert]
        end

        assert_equal 1, alerts.uniq.size, "#{change}: #{alerts.inspect}"
        assert_includes alerts.first, "that person's manager chain", change
      end
    end

    should "add their report to a unit they have no rights over, without an allocation" do
      get edit_tenant_org_unit_path(@org[:platform])
      assert_select "input[name='role']"
      assert_select "input[name='allocation']", count: 0

      post tenant_org_unit_members_path(@org[:platform]), params: { person_ids: [ @org[:dot].id ], role: "Reviewer", allocation: "50" }

      assert_nil flash[:drawer_alert]
      assert_equal [ "Reviewer", nil ], [ membership(:dot, :platform).role, membership(:dot, :platform).allocation ]
    end

    should "not place, move or remove anyone else" do
      before = Rails.configuration.event_store.read.count
      post tenant_org_unit_members_path(@org[:platform]), params: { person_ids: [ @org[:ezra].id ] }
      assert_match REFUSAL, flash[:drawer_alert]
      patch tenant_org_unit_member_path(@org[:platform], @org[:ada].id), params: { unit_id: @org[:payments] }
      delete tenant_org_unit_member_path(@org[:checkout], @org[:cyril].id)

      assert_nil membership(:ezra, :platform)
      assert membership(:ada, :platform)
      assert membership(:cyril, :checkout)
      assert_equal before, Rails.configuration.event_store.read.count
    end

    should "not rename, own or reshape a unit" do
      patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { name: "Billing" } }
      post tenant_org_unit_owners_path(@org[:payments]), params: { person_ids: [ @org[:dot].id ] }
      get new_tenant_org_unit_retirement_path(@org[:payments])
      assert_select "form[action='#{tenant_org_unit_retirement_path(@org[:payments])}']", count: 0
      assert_select "#org-unit-step-blocked", count: 1

      assert_equal "Payments", unit(:payments).name
      assert_empty unit(:payments).own_owners
    end
  end

  context "as a tenant member" do
    setup { sign_in @member_user }

    should "not open the drawer" do
      get edit_tenant_org_unit_path(@org[:platform])

      assert_redirected_to root_path
      assert_equal "You are not authorized to perform this action.", flash[:alert]
    end

    should "not rename, own or staff a unit" do
      patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { name: "Core" } }
      post tenant_org_unit_owners_path(@org[:platform]), params: { person_ids: [ @org[:ada].id ] }
      delete tenant_org_unit_member_path(@org[:platform], @org[:ada].id)

      assert_equal "Platform", unit(:platform).name
      assert_empty unit(:platform).own_owners
      assert membership(:ada, :platform)
    end

    should "not change a unit's type" do
      patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { level_id: @org[:squad] } }

      assert_redirected_to root_path
      assert_equal @org[:team], unit(:platform).level_id
    end

    should "not search people" do
      get candidates_tenant_org_unit_path(@org[:platform], q: "e")

      assert_redirected_to root_path
    end
  end
end
