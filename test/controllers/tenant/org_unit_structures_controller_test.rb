# frozen_string_literal: true

require "test_helper"

# A unit's own structure from its drawer (#494): giving it one, withdrawing
# it, and moving a unit into one. OrgUnitStructureDeclarationsController,
# OrgUnitStructureWithdrawalsController and OrgUnitStructureMovesController.
class Tenant::OrgUnitStructuresControllerTest < ActionDispatch::IntegrationTest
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
    sign_in @admin_user
  end

  def drawer = Nokogiri::HTML5(response.body).at_css("aside#org-graph-drawer")

  def overview = ActsAsTenant.with_tenant(@tenant) { OrgGraph::UnitsOverview.new }

  def type_of(key) = overview.then { it.level_of(it.unit(@org[key])).name }

  def own_types(key) = overview.structures.fetch(@org[key], []).map(&:name)

  def declare_fresh(key, names)
    post tenant_org_unit_structure_declaration_path(@org[key]), params: { start: "fresh", names: }
  end

  should "open the move step when the parent or date isn't a plain value" do
    [ { x: "y" }, [ "zz.9" ] ].each do |value|
      get new_tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: value, on: value }

      assert_response :success
      assert_not_includes response.body, "zz.9"
    end
  end

  should "refuse a structure step's write when its conversion isn't a set of choices, and write nothing" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    events = -> { Rails.configuration.event_store.read.count }
    [ "x", [ "x" ], { @org[:team] => { x: "y" } }, { @org[:squad] => [ "x" ] } ].each do |value|
      [ [ tenant_org_unit_structure_declaration_path(@org[:platform]), { start: "copy", conversion: value } ],
        [ tenant_org_unit_structure_move_path(@org[:platform]), { parent_id: @org[:checkout], conversion: value } ],
        [ tenant_org_unit_structure_withdrawal_path(@org[:checkout]), { conversion: value } ] ].each do |path, params|
        before = events.call
        post path, params: params

        assert_response :redirect
        assert_equal "Conversion must be a set of choices", flash[:drawer_alert], "#{path} #{value.inspect}"
        assert_equal before, events.call
      end
    end
  end

  should "refuse a move whose date isn't a plain value, and leave the unit where it is" do
    [ { x: "y" }, [ "zz.9" ] ].each do |value|
      post tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: @org[:checkout], effective_on: value }

      assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout])
      assert_match(/must be a String/, flash[:drawer_alert], "#{value.inspect} was not refused")
      assert_equal @org[:engineering], overview.unit(@org[:platform]).parent_id
    end
  end

  should "send a move whose parent isn't a plain value back to the unit, not to a move to the top" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })

    [ { x: "y" }, [ "zz.9" ] ].each do |value|
      post tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: value }

      assert_redirected_to edit_tenant_org_unit_path(@org[:payments])
      assert_equal "Choose a unit to move Payments into.", flash[:drawer_alert]
      assert_equal @org[:checkout], overview.unit(@org[:payments]).parent_id

      follow_redirect!
      assert_equal "Choose a unit to move Payments into.", drawer.at_css("#org-unit-alert").text.strip
      assert_not_includes drawer.text, "to the top of the organisation's structure"
      assert_nil drawer.at_css("form[action='#{tenant_org_unit_structure_move_path(@org[:payments])}']")
    end
  end

  should "keep the date a move with a malformed parent was made on" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    yesterday = Date.current.prev_day.iso8601

    post tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: { x: "y" }, effective_on: yesterday }

    assert_redirected_to edit_tenant_org_unit_path(@org[:payments], on: yesterday)
    assert_equal "Choose a unit to move Payments into.", flash[:drawer_alert]
  end

  should "keep a refused move to the top on its step" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    group = overview.structures.fetch(@org[:checkout]).sole

    refused(Operations::OrgGraph::MoveUnit) do
      post tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: "", conversion: { group.id => @org[:squad] } }
    end

    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:payments], conversion: { group.id => @org[:squad] })
    follow_redirect!
    assert_equal "Refused for the test", drawer.at_css("#org-unit-alert").text.strip
    assert_includes drawer.text, "Moving Payments to the top of the organisation's structure"
  end

  should "say which structure is in force in the drawer, and offer an admin their own" do
    get edit_tenant_org_unit_path(@org[:checkout])

    section = drawer.at_css("#org-unit-structure")
    assert_includes section.text, "Its unit type comes from the organisation's structure."
    assert section.at_css("a[aria-label='Give Checkout its own structure']")
  end

  should "give a unit a copy of the structure in force, each type beneath it taking its copy" do
    get new_tenant_org_unit_structure_declaration_path(@org[:checkout])
    assert_includes drawer.at_css("#org-unit-structure-copy").text, "It starts with the types in the organisation's structure"
    assert_includes drawer.at_css("#org-unit-structure-copy").text, "Department, Team, and Squad"
    assert_match(/\A\d+ units? changes? type\.\z/, drawer.at_css("#org-unit-structure-count").text)
    assert_equal "Squad", drawer.at_css("select[name='conversion[#{@org[:squad]}]'] option[selected]").text

    post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_structure_path(@org[:checkout])
    assert_equal %w[Department Team Squad], own_types(:checkout)
    assert_equal "Squad", type_of(:payments)
    assert_not_equal @org[:squad], overview.unit(@org[:payments]).level_id
    assert_equal "Team", type_of(:checkout)
  end

  should "give a unit a copy in which the types its own units hold can sit directly beneath it" do
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_kind_parents(@org[:squad], parent_ids: [ @org[:team] ], top: false, effective_on: Date.current)
    end

    post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_structure_path(@org[:checkout])
    assert_equal %w[Department Team Squad], own_types(:checkout)
    assert_equal "Squad", type_of(:payments)
  end

  should "give a unit new types, each able to sit anywhere in it, and then say so in its drawer" do
    get new_tenant_org_unit_structure_declaration_path(@org[:checkout], fresh: 1)
    assert_equal "Every type can sit anywhere in it for now. Narrow that on the next page.",
                 drawer.at_css("#org-unit-structure-permissive").text

    declare_fresh(:checkout, { @org[:squad] => "Group" })

    assert_equal [ "Group" ], own_types(:checkout)
    assert_equal "Group", type_of(:payments)
    group = overview.structures.fetch(@org[:checkout]).first
    assert group.top
    assert_equal [ group.id ], group.parent_level_ids

    get edit_tenant_org_unit_path(@org[:checkout])
    assert_includes drawer.at_css("#org-unit-own-structure").text, "Checkout has its own structure, which the units beneath it use: Group."
    assert drawer.at_css("a[aria-label=\"Withdraw Checkout's structure\"]")
  end

  should "come back to the step with the reason when the declaration is refused" do
    declare_fresh(:checkout, { @org[:squad] => "" })

    assert_redirected_to new_tenant_org_unit_structure_declaration_path(@org[:checkout], fresh: 1, names: { @org[:squad] => "" })
    assert_predicate flash[:drawer_alert], :present?
    assert_empty own_types(:checkout)
  end

  should "withdraw a unit's structure, each type beneath it taking a type of the one above" do
    declare_fresh(:checkout, { @org[:squad] => "Squad" })
    group = overview.structures.fetch(@org[:checkout]).first

    get new_tenant_org_unit_structure_withdrawal_path(@org[:checkout])
    assert_equal "Squad", drawer.at_css("select[name='conversion[#{group.id}]'] option[selected]").text

    post tenant_org_unit_structure_withdrawal_path(@org[:checkout]), params: { conversion: { group.id => @org[:squad] } }

    assert_redirected_to tenant_org_graph_path(unit: @org[:checkout])
    assert_empty own_types(:checkout)
    assert_equal @org[:squad], overview.unit(@org[:payments]).level_id
  end

  should "send a move into another structure to a step that asks what each type becomes, then move it" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    group = overview.structures.fetch(@org[:checkout]).first

    get edit_tenant_org_unit_path(@org[:platform])
    assert_equal %w[Checkout Payments], drawer.css("#org-unit-parent optgroup option").map { it.text.gsub(/[[:space:]]/, "") }

    patch tenant_org_unit_path(@org[:platform]), params: { org_unit: { parent_id: @org[:checkout] } }
    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout])

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout])
    assert_not_includes drawer.text, "one way"
    assert drawer.at_css("select[name='conversion[#{@org[:team]}]']")

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], conversion: { @org[:team] => group.id } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform])
    assert_equal "Moved Platform into Checkout's structure. Its type is now Group.", flash[:notice]
    assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    assert_equal "Group", type_of(:platform)
  end

  should "move a unit out of a structure, each type preselecting the one it held there before (#521)" do
    declare_fresh(:checkout, { @org[:squad] => "Team" })
    assert_equal "Team", type_of(:payments)

    get edit_tenant_org_unit_path(@org[:payments])
    assert_equal %w[None(atthetop) Engineering Platform], drawer.css("#org-unit-parent optgroup option").map { it.text.gsub(/[[:space:]]/, "") }

    get new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: @org[:platform])
    assert_includes drawer.text, "takes it out of Checkout's structure into the organisation's structure"
    assert_includes drawer.text, "Each type in Checkout's structure becomes a type in the organisation's structure"
    held = overview.unit(@org[:payments]).level_id
    assert_equal "Squad", drawer.at_css("select[name='conversion[#{held}]'] option[selected]").text

    post tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: @org[:platform], conversion: { held => @org[:squad] } }

    assert_equal "Moved Payments into the organisation's structure. Its type is now Squad.", flash[:notice]
    assert_equal @org[:platform], overview.unit(@org[:payments]).parent_id
    assert_equal @org[:squad], overview.unit(@org[:payments]).level_id
  end

  should "move a unit out of a structure to the top of the organisation's (#521)" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    group = overview.structures.fetch(@org[:checkout]).sole

    patch tenant_org_unit_path(@org[:payments]), params: { org_unit: { parent_id: "" } }
    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: "")

    get new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: "")
    assert_includes drawer.text, "Moving Payments to the top of the organisation's structure takes it out of Checkout's structure"
    assert_equal "Squad", drawer.at_css("select[name='conversion[#{group.id}]'] option[selected]").text

    post tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: "", conversion: { group.id => @org[:squad] } }

    assert_equal "Moved Payments into the organisation's structure. Its type is now Squad.", flash[:notice]
    assert_equal [ nil, @org[:squad] ], overview.unit(@org[:payments]).then { [ it.parent_id, it.level_id ] }
  end

  should "offer a unit moving to the top only the types that may sit there (#521)" do
    declare_fresh(:checkout, { @org[:squad] => "Squad" })
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_kind_parents(@org[:squad], parent_ids: [ @org[:team] ], top: false, effective_on: Date.current)
    end
    held = overview.unit(@org[:payments]).level_id

    get new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: "")

    options = drawer.css("select[name='conversion[#{held}]'] option")
    assert_equal %w[Team], options.map(&:text)
    assert_empty options.css("[selected]")
  end

  should "not turn a parent that is no longer live into a move to the top (#521)" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })

    get new_tenant_org_unit_structure_move_path(@org[:payments], parent_id: SecureRandom.uuid_v7)

    assert_includes drawer.text, "Payments can't move into another structure from here."
    assert_nil drawer.at_css("input[name='parent_id']")
  end

  should "not turn a parent that isn't a plain value into a move to the top" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })

    [ { x: "y" }, [ @org[:platform] ] ].each do |value|
      get new_tenant_org_unit_structure_move_path(@org[:payments]), params: { parent_id: value }

      assert_includes drawer.text, "Payments can't move into another structure from here."
      assert_nil drawer.at_css("input[name='parent_id']")
    end
  end

  should "move a unit that declares a structure into another, saying it keeps its own (#521)" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    declare_fresh(:platform, [ "Tribe" ])

    get edit_tenant_org_unit_path(@org[:checkout])
    assert_equal %w[Platform], drawer.css("#org-unit-parent optgroup option").map { it.text.gsub(/[[:space:]]/, "") }

    get new_tenant_org_unit_structure_move_path(@org[:checkout], parent_id: @org[:platform])
    assert_includes drawer.text, "takes it out of the organisation's structure into Platform's structure, so it changes type"
    assert_includes drawer.text, "Checkout keeps its own structure, and the units in it keep their types."

    tribe = overview.structures.fetch(@org[:platform]).sole
    post tenant_org_unit_structure_move_path(@org[:checkout]), params: { parent_id: @org[:platform], conversion: { @org[:team] => tribe.id } }

    assert_equal "Moved Checkout into Platform's structure. Its type is now Tribe.", flash[:notice]
    assert_equal "Tribe", type_of(:checkout)
    assert_equal "Group", type_of(:payments)
  end

  # Checkout's structure of Groups, standing from three days ago, withdrawn
  # the day after and declared again today.
  def withdrawn_between(held: @org[:squad])
    group = SecureRandom.uuid_v7
    levels = [ { level_id: group, name: "Group", parent_level_ids: [], top: true } ]
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      handler = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
      handler.declare_structure(@org[:checkout], levels:, conversion: { held => group }, effective_on: Date.current - 3)
      handler.withdraw_structure(@org[:checkout], conversion: { group => held }, effective_on: Date.current - 2)
      handler.declare_structure(@org[:checkout], levels:, conversion: { held => group }, effective_on: Date.current)
    end
    group
  end

  def withdrawn_choices = drawer.at_css("#org-unit-withdrawn-conversion")

  def options(name) = drawer.css("select[name='#{name}'] option").map(&:text)

  should "ask what each type becomes on the days a structure stood withdrawn, then move across them (#983)" do
    group = withdrawn_between
    since = (Date.current - 3).iso8601

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout])
    assert_nil withdrawn_choices

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: since)
    assert_includes drawer.text, "Checkout's structure stood withdrawn on some of the days from #{since}. On those days it sits in the organisation's structure."
    assert_equal "On the days Checkout's structure stood withdrawn, each type becomes a type in the organisation's structure",
                 withdrawn_choices.at_css("legend").text
    assert_equal %w[Squad], options("withdrawn_conversion[#{@org[:team]}]")

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: since, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: since)
    assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    assert_equal "Group", type_of(:platform)
    stood = ActsAsTenant.with_tenant(@tenant) { OrgGraph::AsOf.new(context: pundit_context, date: Date.current - 2).call }
    assert_equal @org[:squad], stood.units.find { it.id == @org[:platform] }.level_id
  end

  should "offer the withdrawn days only the types that stood above then, not one added since (#983)" do
    withdrawn_between
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
                                       .add_level(SecureRandom.uuid_v7, "Band", parent_ids: [ @org[:team] ], top: false, effective_on: Date.current)
    end

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 3).iso8601)

    assert_response :success
    assert_equal %w[Squad], options("withdrawn_conversion[#{@org[:team]}]")
  end

  should "offer the types of a structure above as they stood, though it has been withdrawn since (#983)" do
    crew = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      handler = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
      handler.declare_structure(@org[:engineering], levels: [ { level_id: crew, name: "Crew", parent_level_ids: [ crew ], top: true } ],
                                                    conversion: { @org[:team] => crew, @org[:squad] => crew }, effective_on: Date.current - 10)
    end
    withdrawn_between(held: crew)
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
                                       .withdraw_structure(@org[:engineering], conversion: { crew => @org[:team] }, effective_on: Date.current)
    end

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 3).iso8601)

    assert_response :success
    assert_includes drawer.text, "On those days it sits in Engineering's structure."
  end

  should "leave out the withdrawn days' choices when the structure above them has gone (#983)" do
    withdrawn_between
    loaded = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_structure }
    gone = SecureRandom.uuid_v7
    checkout = @org[:checkout]
    loaded.define_singleton_method(:structures_held_across) { |*| [ checkout, gone ] }

    OrgGraph::Repository.stub(:new, Struct.new(:load_structure).new(loaded)) do
      get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 3).iso8601)
    end

    assert_response :success
    assert_nil withdrawn_choices
  end

  should "ask for the withdrawn days' types when the step's date is changed to one across them (#983)" do
    group = withdrawn_between
    since = (Date.current - 3).iso8601

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: since, conversion: { @org[:team] => group } }

    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: since,
                                                                                  conversion: { @org[:team] => group })
    assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    follow_redirect!
    assert_equal "Checkout's structure stood withdrawn on some of the days from #{since}. Say what each type becomes on those days.",
                 drawer.at_css("#org-unit-alert").text.strip
    assert withdrawn_choices
    assert_equal "Group", selected("conversion[#{@org[:team]}]")
  end

  should "move without the withdrawn days' choices once the date no longer holds across a withdrawal (#983)" do
    group = withdrawn_between

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: Date.current.iso8601, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform])
    assert_equal "Group", type_of(:platform)
  end

  should "keep each withdrawn day's type chosen when a move is refused (#983)" do
    group = withdrawn_between
    since = (Date.current - 3).iso8601

    refused(Operations::OrgGraph::MoveUnit) do
      post tenant_org_unit_structure_move_path(@org[:platform]),
           params: { parent_id: @org[:checkout], effective_on: since, conversion: { @org[:team] => group },
                     withdrawn_conversion: { @org[:team] => @org[:squad] } }
    end
    follow_redirect!

    assert_equal "Squad", selected("withdrawn_conversion[#{@org[:team]}]")
  end

  should "refuse withdrawn days' choices that aren't a set of choices (#983)" do
    withdrawn_between

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: (Date.current - 3).iso8601, withdrawn_conversion: "x" }
    follow_redirect!

    assert_equal "Withdrawn conversion must be a set of choices", drawer.at_css("#org-unit-alert").text.strip
    assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
  end

  # Checkout's structure of Groups, declared ten days ago and withdrawn five days ago.
  def withdrawn_since
    group = SecureRandom.uuid_v7
    levels = [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ]
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      handler.declare_structure(@org[:checkout], levels:, conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
    end
    group
  end

  should "move a unit into a structure on the days it stood declared, though it stands withdrawn today (#988)" do
    group = withdrawn_since
    on = (Date.current - 8).iso8601

    patch tenant_org_unit_path(@org[:platform]), params: { effective_on: on, org_unit: { parent_id: @org[:checkout] } }
    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on:)
    follow_redirect!

    assert_includes drawer.text, "Moving Platform under Checkout from #{on} takes it out of the organisation's structure " \
                                 "into Checkout's structure, which stood declared then and stands withdrawn today, so it changes type."
    assert_equal %w[Group], options("conversion[#{@org[:team]}]")
    assert_equal %w[Squad], options("withdrawn_conversion[#{@org[:team]}]")

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: on, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on:)
    assert_equal "Moved Platform into Checkout's structure from #{on}.", flash[:notice]
    assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    assert_equal "Squad", type_of(:platform)
    stood = ActsAsTenant.with_tenant(@tenant) { OrgGraph::AsOf.new(context: pundit_context, date: Date.current - 7).call }
    assert_equal group, stood.units.find { it.id == @org[:platform] }.level_id
  end

  should "say a move dated on a withdrawn day joins the structure only on its declared days (#988)" do
    group = SecureRandom.uuid_v7
    levels = [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ]
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      handler.declare_structure(@org[:checkout], levels:, conversion: { @org[:squad] => group }, effective_on: Date.current - 20)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 15)
      handler.declare_structure(@org[:checkout], levels:, conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
    end
    on = (Date.current - 12).iso8601

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on:)

    assert_includes drawer.text, "Moving Platform under Checkout from #{on} takes it out of the organisation's structure " \
                                 "into Checkout's structure on the days that structure stood declared. It stood withdrawn on " \
                                 "#{on} and stands withdrawn today, so it changes type on those days."
    assert_not_includes drawer.text, "stood declared then"

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: on, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }

    assert_equal "Moved Platform under Checkout from #{on}, into Checkout's structure on the days it stood declared.", flash[:notice]
    assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
  end

  should "ask for the withdrawn days' types of a move dated into a structure since withdrawn, naming it (#988)" do
    group = withdrawn_since
    on = (Date.current - 8).iso8601

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: on, conversion: { @org[:team] => group } }

    assert_equal "Checkout's structure stood withdrawn on some of the days from #{on}. Say what each type becomes on those days.",
                 flash[:drawer_alert]
    assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
  end

  should "name the structure a refused move dated into a since-withdrawn one joins, and ask only for another date (#988)" do
    withdrawn_since
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: pundit_context).add_level(SecureRandom.uuid_v7, "Cell", effective_on: Date.current - 3)
    end
    on = (Date.current - 8).iso8601

    get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on:)

    assert_includes drawer.text, "into Checkout's structure, which stood declared then and stands withdrawn today"
    assert_equal "The rules above Checkout's structure changed on #{Date.current - 3}, so date the move then or later.",
                 drawer.at_css("#org-unit-step-refused").text
    assert_empty drawer.css("select[name^='conversion'], select[name^='withdrawn_conversion']")
    form = drawer.at_css("form[action='#{tenant_org_unit_path(@org[:platform])}']")
    assert_equal [ "patch", @org[:checkout], on ],
                 %w[_method org_unit[parent_id] effective_on].map { form.at_css("input[name='#{it}']")["value"] }

    later = (Date.current - 3).iso8601
    patch tenant_org_unit_path(@org[:platform]), params: { effective_on: later, org_unit: { parent_id: @org[:checkout] } }
    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: later)
    assert_equal "Team can't sit under Team", flash[:drawer_alert]
  end

  should "come back from a write refused for the declared days to the step that names the structure it joins (#988)" do
    group, band = Array.new(2) { SecureRandom.uuid_v7 }
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                 conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 7)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: band, name: "Band", parent_level_ids: [ band ], top: true } ],
                                                 conversion: { @org[:squad] => band }, effective_on: Date.current - 6)
      handler.withdraw_structure(@org[:checkout], conversion: { band => @org[:squad] }, effective_on: Date.current - 5)
    end
    on = (Date.current - 8).iso8601

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: on, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }
    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on:,
                                                                  conversion: { @org[:team] => group },
                                                                  withdrawn_conversion: { @org[:team] => @org[:squad] })
    follow_redirect!

    refusal = "Checkout's structure had other rules from #{Date.current - 6}, so date the move then or later"
    assert_equal refusal, drawer.at_css("#org-unit-alert").text.strip
    assert_includes drawer.text, "into Checkout's structure, which stood declared then and stands withdrawn today"
    assert_equal "#{refusal}.", drawer.at_css("#org-unit-step-refused").text
    assert_empty drawer.css("select[name^='conversion']")
    assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
  end

  should "leave a dated move across a structure whose unit above has gone to the plain move (#988)" do
    withdrawn_since
    checkout, gone = @org[:checkout], SecureRandom.uuid_v7
    repository = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new }
    loaded = ActsAsTenant.with_tenant(@tenant) { repository.load_structure }
    loaded.define_singleton_method(:structures_held_across) { |*| [ checkout, gone ] }
    repository.define_singleton_method(:load_structure) { loaded }
    on = (Date.current - 8).iso8601

    OrgGraph::Repository.stub(:new, repository) do
      patch tenant_org_unit_path(@org[:platform]), params: { effective_on: on, org_unit: { parent_id: checkout } }
    end

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on:)
    assert flash[:drawer_alert].present?
  end

  should "make a plain move of a step whose date is changed to one after the withdrawal (#988)" do
    group = withdrawn_since
    later = (Date.current - 3).iso8601

    post tenant_org_unit_structure_move_path(@org[:platform]),
         params: { parent_id: @org[:checkout], effective_on: later, conversion: { @org[:team] => group },
                   withdrawn_conversion: { @org[:team] => @org[:squad] } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: later)
    assert_equal "Team can't sit under Team", flash[:drawer_alert]
    assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
  end

  should "leave a move dated after the withdrawal to the plain move, and its checks (#988)" do
    withdrawn_since

    patch tenant_org_unit_path(@org[:platform]), params: { effective_on: (Date.current - 3).iso8601, org_unit: { parent_id: @org[:checkout] } }

    assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on: (Date.current - 3).iso8601)
    assert_equal "Team can't sit under Team", flash[:drawer_alert]
  end

  def pundit_context
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil)
    end
  end

  def refused(operation, &)
    operation.stub(:call, ->(**) { raise OrgGraph::Authorization::Refused, "Refused for the test" }, &)
  end

  def selected(name) = drawer.at_css("select[name='#{name}'] option[selected]")&.text

  should "tell an admin a unit the move step can't find isn't in the Org Graph" do
    get new_tenant_org_unit_structure_move_path(SecureRandom.uuid_v7, parent_id: @org[:checkout])

    assert_redirected_to tenant_org_graph_path
    assert_equal "That unit isn't in the Org Graph.", flash[:alert]
  end

  should "keep each type chosen when a move is refused (#526)" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })
    pod = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
                                       .add_level(pod, "Pod", structure_unit_id: @org[:checkout], effective_on: Date.current)
    end

    refused(Operations::OrgGraph::MoveUnit) do
      post tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: @org[:checkout], conversion: { @org[:team] => pod } }
    end
    follow_redirect!

    assert_equal "Refused for the test", drawer.at_css("#org-unit-alert").text.strip
    assert_equal "Pod", selected("conversion[#{@org[:team]}]")
  end

  should "keep each type chosen when a copied structure is refused (#526)" do
    refused(Operations::OrgGraph::DeclareStructure) do
      post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "copy", conversion: { @org[:squad] => @org[:team] } }
    end
    follow_redirect!

    assert_equal "Team", selected("conversion[#{@org[:squad]}]")
  end

  should "keep each name given when a fresh structure is refused (#526)" do
    refused(Operations::OrgGraph::DeclareStructure) { declare_fresh(:checkout, { @org[:squad] => "Guild" }) }
    follow_redirect!

    assert_equal "Guild", drawer.at_css("input[name='names[#{@org[:squad]}]']")["value"]
  end

  should "open the ordinary step from a link carrying nested junk where a choice belongs" do
    junk = { "nested" => { "deeper" => "x" } }

    get new_tenant_org_unit_structure_declaration_path(@org[:checkout], conversion: { @org[:squad] => junk })
    assert_response :success
    assert_equal "Squad", selected("conversion[#{@org[:squad]}]")

    get new_tenant_org_unit_structure_declaration_path(@org[:checkout], fresh: 1, names: { @org[:squad] => junk })
    assert_response :success
    assert_equal "Squad", drawer.at_css("input[name='names[#{@org[:squad]}]']")["value"]

    get new_tenant_org_unit_structure_declaration_path(@org[:checkout], fresh: 1, names: { @org[:squad] => [ "a", "b" ] })
    assert_response :success
    assert_equal "Squad", drawer.at_css("input[name='names[#{@org[:squad]}]']")["value"]
  end

  context "as Checkout's owner" do
    setup do
      @owner_user = owner_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: owner_user, person: @org[:ada], role: :member)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:checkout], @org[:ada].id, effective_on: "2026-01-01")
      end
      sign_out @admin_user
      sign_in owner_user
    end

    should "open the structure steps for a unit they own, and for none elsewhere" do
      get new_tenant_org_unit_structure_declaration_path(@org[:payments])
      assert_response :success

      [ new_tenant_org_unit_structure_declaration_path(@org[:platform]),
        new_tenant_org_unit_structure_withdrawal_path(@org[:platform]) ].each do |path|
        get path
        assert_redirected_to root_path, path
      end
    end

    should "learn nothing of a withdrawal by moving a unit out of their reach (#983)" do
      owner_user = @owner_user
      sign_out owner_user
      sign_in @admin_user
      withdrawn_between
      sign_out @admin_user
      sign_in owner_user

      post tenant_org_unit_structure_move_path(@org[:platform]),
           params: { parent_id: @org[:checkout], effective_on: (Date.current - 3).iso8601 }

      assert_not_includes flash[:drawer_alert].to_s, "withdrawn"
    end

    should "already read the withdrawal a blocked move step names, and every unit it can name (#983)" do
      owner_user = @owner_user
      sign_out owner_user
      sign_in @admin_user
      withdrawn_between
      ActsAsTenant.with_tenant(@tenant) do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.remove_unit_owner(@org[:checkout], @org[:ada].id, effective_on: Date.current)
        handler.add_unit_owner(@org[:platform], @org[:ada].id, effective_on: Date.current)
      end
      sign_out @admin_user
      sign_in owner_user

      get tenant_org_graph_path(unit: @org[:checkout])

      assert_response :success
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Withdrew its structure/
      tree = Nokogiri::HTML5(response.body).css("nav[aria-labelledby='org-graph-tree-label'] a[href*='unit=']")
      assert_equal %w[Engineering Checkout Payments Platform], tree.map { it.at_css("span span").text }
    end
  end

  def move_frame = Nokogiri::HTML5(response.body).at_css("turbo-frame##{Views::Tenant::OrgGraph::UnitDrawer::MOVE_FRAME_ID}")

  def dated_group = move_frame&.at_css("select[name='org_unit[parent_id]'] optgroup[label*='since withdrawn']")

  def names(options) = options.map { it.text.sub(/\A[[:space:]]+/, "") }

  def parent_options = names(move_frame.css("select[name='org_unit[parent_id]'] option"))

  def step_takes_move?(unit, parent_id, on)
    get new_tenant_org_unit_structure_move_path(unit, parent_id:, on:)
    page = Nokogiri::HTML(response.body)
    page.at_css("#org-unit-step-refused").nil? &&
      page.at_css("form[action='#{tenant_org_unit_structure_move_path(unit)}'] select[name^='conversion[']").present?
  end

  # Whether the move command takes the move on that day with some type on
  # each side, writing nothing.
  def command_takes?(unit, parent_id, on)
    ActsAsTenant.with_tenant(@tenant) do
      declared = OrgGraph::Repository.new.load_structure.declared_rules_held_across(unit, parent_id, on)&.fitting_kind_ids || []
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      declared.product([ @org[:team], @org[:squad] ]).any? do |into, back|
        ActiveRecord::Base.transaction(requires_new: true) do
          handler.move_unit(unit, parent_id, effective_on: on, conversion: { @org[:team] => into }, withdrawn_conversion: { @org[:team] => back })
          raise ActiveRecord::Rollback
        end
        true
      rescue RuntimeError, ArgumentError
        false
      end
    end
  end

  def frame_get(unit, on: nil, chosen: nil)
    get edit_tenant_org_unit_path(unit, **{ on:, chosen: }.compact),
        headers: { "Turbo-Frame" => Views::Tenant::OrgGraph::UnitDrawer::MOVE_FRAME_ID }
  end

  should "offer, for a past date, a parent whose structure stood declared then, and lead to the move step (#1165)" do
    withdrawn_since
    on = (Date.current - 8).iso8601

    frame_get(@org[:platform])
    assert_nil dated_group
    assert_not_includes parent_options, "Checkout"

    frame_get(@org[:platform], on:)
    assert_equal "On #{Date.iso8601(on).strftime('%-d %b %Y')}, into a structure since withdrawn", dated_group["label"]
    assert_equal %w[Checkout], names(dated_group.css("option")), "no type of Platform may sit under Payments on the withdrawn days"
    assert_equal [ @org[:checkout] ], dated_group.css("option").map { it["value"] }

    patch tenant_org_unit_path(@org[:platform]), params: { effective_on: on, org_unit: { parent_id: @org[:checkout] } }
    assert_redirected_to new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on:)
  end

  should "keep the parent picked before the date changed while the new date still offers it (#1165)" do
    withdrawn_since
    on = (Date.current - 8).iso8601
    selected = -> { move_frame.at_css("select[name='org_unit[parent_id]'] option[selected]") }

    frame_get(@org[:platform], on:, chosen: @org[:checkout])
    assert_equal @org[:checkout], selected.call["value"]

    where_it_is = ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[:platform]).parent_id }
    frame_get(@org[:platform], chosen: @org[:checkout])
    assert_equal where_it_is, selected.call["value"]

    frame_get(@org[:platform], on:, chosen: SecureRandom.uuid_v7)
    assert_equal where_it_is, selected.call["value"]
  end

  should "keep a pick of the top of the organisation's structure across a date change (#1165)" do
    declare_fresh(:checkout, { @org[:squad] => "Group" })

    frame_get(@org[:payments], chosen: "top")
    top = move_frame.at_css("optgroup[label='Into another structure, changing types'] option[value='']")
    assert top.key?("selected")
    assert_equal [ top.text ], move_frame.css("select[name='org_unit[parent_id]'] option[selected]").map(&:text)
  end

  should "offer nothing more for a day the structure didn't stand declared, nor for today (#1165)" do
    withdrawn_since

    [ nil, Date.current.iso8601, (Date.current - 12).iso8601, (Date.current - 3).iso8601, "not-a-date" ].each do |on|
      frame_get(@org[:platform], on:)
      assert_nil dated_group, "offered for #{on.inspect}"
    end
  end

  should "leave out a parent the structure refuses for that date (#1165)" do
    group = SecureRandom.uuid_v7
    pod = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                 conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 8)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: pod, name: "Pod", parent_level_ids: [ pod ], top: true } ],
                                                 conversion: { @org[:squad] => pod }, effective_on: Date.current - 6)
      handler.withdraw_structure(@org[:checkout], conversion: { pod => @org[:squad] }, effective_on: Date.current - 4)
    end

    frame_get(@org[:platform], on: (Date.current - 9).iso8601)
    assert_nil dated_group

    frame_get(@org[:platform], on: (Date.current - 5).iso8601)
    assert_equal %w[Checkout], names(dated_group.css("option"))
  end

  should "offer on each date exactly the parents whose move step takes the move (#1165)" do
    group = SecureRandom.uuid_v7
    pod = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: pundit_context)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                 conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 8)
      handler.declare_structure(@org[:checkout], levels: [ { level_id: pod, name: "Pod", parent_level_ids: [ pod ], top: true } ],
                                                 conversion: { @org[:squad] => pod }, effective_on: Date.current - 6)
      handler.withdraw_structure(@org[:checkout], conversion: { pod => @org[:squad] }, effective_on: Date.current - 4)
    end

    (3..11).each do |days_ago|
      on = (Date.current - days_ago).iso8601
      frame_get(@org[:platform], on:)
      offered = dated_group ? names(dated_group.css("option")) : []
      taken = %i[checkout payments].select { step_takes_move?(@org[:platform], @org[it], on) && command_takes?(@org[:platform], @org[it], on) }
                                   .map { it.to_s.capitalize }

      assert_equal taken, offered, "on #{on}"
    end
    assert_equal @org[:engineering], overview.unit(@org[:platform]).parent_id
  end

  context "as Platform's owner, with no right to Checkout's structure" do
    setup do
      @owner_user = owner_user = create(:user)
      withdrawn_since
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: owner_user, person: @org[:ada], role: :member)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-01-01")
      end
      sign_out @admin_user
      sign_in owner_user
    end

    should "get the plain move's refusal for a move dated into a structure since withdrawn, and learn nothing of it (#988)" do
      on = (Date.current - 8).iso8601

      patch tenant_org_unit_path(@org[:platform]), params: { effective_on: on, org_unit: { parent_id: @org[:checkout] } }
      assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on:)
      alert = flash[:drawer_alert]
      follow_redirect!

      [ alert.to_s, drawer.text ].each do |said|
        assert_no_match(/withdrawn|Checkout's structure|Group/, said)
      end
      assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    end

    should "learn nothing of it by opening the move step directly (#988)" do
      get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 8).iso8601)

      assert_response :success
      assert_equal "Platform can't move into another structure from here. Choose a parent in its drawer.",
                   drawer.at_css("#org-unit-step-blocked").text
      assert_no_match(/withdrawn|Checkout's structure|Group/, response.body)
    end

    should "see exactly today's parents in the move frame for a past date, and learn nothing of the structure (#1165)" do
      frame_get(@org[:platform])
      today = parent_options

      frame_get(@org[:platform], on: (Date.current - 8).iso8601)
      assert_equal today, parent_options
      assert_nil move_frame.at_css("optgroup[label*='withdrawn']")
      assert_no_match(/withdrawn|Checkout's structure|Group/, response.body)
    end

    should "get the same from the move step's own write (#988)" do
      on = (Date.current - 8).iso8601

      post tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: @org[:checkout], effective_on: on }

      assert_redirected_to edit_tenant_org_unit_path(@org[:platform], on:)
      assert_no_match(/withdrawn|Checkout's structure|Group/, flash[:drawer_alert].to_s)
      assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
    end
  end

  context "as a tenant member" do
    setup do
      sign_out @admin_user
      sign_in @member_user
    end

    should "not open a structure step, nor change a structure" do
      [ new_tenant_org_unit_structure_declaration_path(@org[:checkout]),
        new_tenant_org_unit_structure_withdrawal_path(@org[:checkout]),
        new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout]) ].each do |path|
        get path
        assert_redirected_to root_path
      end

      declare_fresh(:checkout, { @org[:squad] => "Group" })
      assert_redirected_to root_path
      assert_empty own_types(:checkout)
    end

    should "learn nothing of a withdrawal from a move step they can't open (#983)" do
      sign_out @member_user
      sign_in @admin_user
      withdrawn_between
      sign_out @admin_user
      sign_in @member_user

      get new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 3).iso8601)

      assert_redirected_to root_path
      assert_not_includes response.body, "withdrawn"
    end

    should "neither withdraw a structure nor move a unit into one" do
      sign_out @member_user
      sign_in @admin_user
      declare_fresh(:checkout, { @org[:squad] => "Group" })
      group = overview.structures.fetch(@org[:checkout]).sole
      sign_out @admin_user
      sign_in @member_user

      post tenant_org_unit_structure_withdrawal_path(@org[:checkout]), params: { conversion: { group.id => @org[:squad] } }
      assert_redirected_to root_path
      post tenant_org_unit_structure_move_path(@org[:platform]), params: { parent_id: @org[:checkout], conversion: { @org[:team] => group.id } }
      assert_redirected_to root_path

      assert_equal %w[Group], own_types(:checkout)
      assert_equal "Group", type_of(:payments)
      assert_not_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
      assert_equal "Team", type_of(:platform)
    end
  end
end
