# frozen_string_literal: true

require "application_system_test_case"

# A unit's own structure from its drawer (#494): giving it one, and moving a
# unit into it and back out (#521), at both widths.
class Tenant::OrgUnitStructureSystemTest < ApplicationSystemTestCase
  include OrgGraphFixture

  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
    end
    @org = build_org_graph(@tenant)
  end

  def overview = ActsAsTenant.with_tenant(@tenant) { OrgGraph::UnitsOverview.new }

  def type_of(key) = overview.then { it.level_of(it.unit(@org[key])).name }

  def own_types(key) = overview.structures.fetch(@org[key], []).map(&:name)

  def top_types = ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.top_structure.pluck(:name) }

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "at #{viewport}" do
      setup do
        resize_page_to(*size)
        sign_in_as(@admin_user)
      end

      should "give a unit new types from its drawer, and land on its structure's own page" do
        visit edit_tenant_org_unit_path(@org[:checkout])
        within("#org-unit-structure") { assert_text "Its unit type comes from the organisation's structure." }

        click_link_with_js_fallback "Give it its own structure", expect_selector: "#org-unit-structure-copy"
        click_link_with_js_fallback "New types", expect_selector: "#org-unit-structure-permissive"
        js_fill_in "names[#{@org[:squad]}]", with: "Group"
        assert_no_sideways_overflow
        screenshot("declare_step_#{viewport}")

        click_button_with_js_fallback "Give Checkout its own structure",
                                      expect_text: "Checkout has its own structure. Say here where each of its types can sit."
        within("#org-graph-levels-#{@org[:checkout]}") { assert_text "Group" }
        assert_current_path edit_tenant_org_structure_path(@org[:checkout])
        assert_equal "Group", type_of(:payments)
      end

      should "move a unit into another unit's structure, asking what each of its types becomes" do
        group = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
                                           .declare_structure(@org[:checkout],
                                                              levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                              conversion: { @org[:squad] => group }, effective_on: Date.current)
        end
        visit edit_tenant_org_unit_path(@org[:platform])
        assert_selector "#org-graph-drawer-title", text: "Platform"

        select "Checkout", from: "org-unit-parent"
        # Three forms in the drawer say "Move", so submit the parent's own.
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_selector "select[name='conversion[#{@org[:team]}]']"
        assert_no_text "one way"
        assert_no_sideways_overflow
        screenshot("move_step_#{viewport}")

        click_button_with_js_fallback "Move Platform", expect_text: "Moved Platform into Checkout's structure. Its type is now Group."
        screenshot("moved_#{viewport}")
        assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
        assert_equal "Group", type_of(:platform)
      end

      should "move a unit across the days a structure stood withdrawn, asking what each type is then (#983)" do
        group = SecureRandom.uuid_v7
        levels = [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ]
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          structure = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
          structure.declare_structure(@org[:checkout], levels:, conversion: { @org[:squad] => group }, effective_on: Date.current - 3)
          structure.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 2)
          structure.declare_structure(@org[:checkout], levels:, conversion: { @org[:squad] => group }, effective_on: Date.current)
        end
        visit new_tenant_org_unit_structure_move_path(@org[:platform], parent_id: @org[:checkout], on: (Date.current - 3).iso8601)

        within("#org-unit-withdrawn-conversion") do
          assert_text "On the days Checkout's structure stood withdrawn, each type becomes a type in the organisation's structure"
          select "Squad", from: "org-unit-withdrawn-convert-#{@org[:team]}"
        end
        assert_no_sideways_overflow
        screenshot("move_across_withdrawal_step_#{viewport}")

        click_button_with_js_fallback "Move Platform", expect_text: "Moved Platform into Checkout's structure. Its type is now Group."
        assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
        assert_equal "Group", type_of(:platform)
      end

      should "offer a parent that fits only on the date chosen, and move into it (#1165)" do
        group = SecureRandom.uuid_v7
        on = (Date.current - 8).iso8601
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          structure = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
          structure.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                       conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
          structure.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
        end
        visit edit_tenant_org_unit_path(@org[:platform])
        assert_selector "#org-graph-drawer-title", text: "Platform"
        assert_no_selector "#org-unit-parent optgroup[label*='since withdrawn']"

        date_to = lambda do |day|
          page.execute_script(<<~JS, day)
            const field = document.getElementById("org-unit-effective-on")
            field.value = arguments[0]
            field.dispatchEvent(new Event("change", { bubbles: true }))
          JS
          assert_selector "#org-unit-parent optgroup[label='On #{Date.iso8601(day).strftime('%-d %b %Y')}, into a structure since withdrawn']"
        end
        date_to.call((Date.current - 9).iso8601)
        assert_no_sideways_overflow
        screenshot("dated_parents_#{viewport}")

        select "None (at the top)", from: "org-unit-parent"
        date_to.call((Date.current - 7).iso8601)
        assert_equal "None (at the top)", find_by_id("org-unit-parent").find("option:checked").text

        page.execute_script(<<~JS, (Date.current - 9).iso8601)
          window.parentLoads = 0
          document.addEventListener("turbo:before-fetch-request", () => window.parentLoads++)
          const field = document.getElementById("org-unit-effective-on")
          for (const typed of ["0002-12-19", "0020-12-19", "0202-12-19", arguments[0]]) {
            field.value = typed
            field.dispatchEvent(new Event("change", { bubbles: true }))
          }
        JS
        assert_selector "#org-unit-parent optgroup[label='On #{(Date.current - 9).strftime('%-d %b %Y')}, into a structure since withdrawn']"
        assert_equal 1, page.evaluate_script("window.parentLoads"), "a year typed digit by digit loads the parents once"

        select "Checkout", from: "org-unit-parent"
        date_to.call(on)
        assert_equal @org[:checkout], find_by_id("org-unit-parent").value
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_text "which stood declared then and stands withdrawn today"
        select "Group", from: "org-unit-convert-#{@org[:team]}"

        click_button_with_js_fallback "Move Platform", expect_text: "Moved Platform into Checkout's structure from #{on}."
        assert_equal @org[:checkout], overview.unit(@org[:platform]).parent_id
      end

      should "move a unit into a structure on the days it stood declared, though it stands withdrawn today (#988)" do
        group = SecureRandom.uuid_v7
        ledger = SecureRandom.uuid_v7
        on = (Date.current - 8).iso8601
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          structure = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
          structure.create_unit(ledger, "Ledger", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-01-01")
          structure.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                       conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
          structure.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
        end
        visit edit_tenant_org_unit_path(ledger, on:)
        assert_selector "#org-graph-drawer-title", text: "Ledger"

        select "Checkout", from: "org-unit-parent"
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_text "which stood declared then and stands withdrawn today"
        select "Group", from: "org-unit-convert-#{@org[:squad]}"
        within("#org-unit-withdrawn-conversion") { select "Squad", from: "org-unit-withdrawn-convert-#{@org[:squad]}" }
        assert_no_sideways_overflow
        screenshot("move_into_since_withdrawn_step_#{viewport}")

        click_button_with_js_fallback "Move Ledger", expect_text: "Moved Ledger into Checkout's structure from #{on}."
        assert_equal @org[:checkout], overview.unit(ledger).parent_id
        assert_equal "Squad", overview.then { it.level_of(it.unit(ledger)).name }
      end

      should "move a unit back out of a structure, each type preselected as it was before (#521)" do
        group = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          structure = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
          structure.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                       conversion: { @org[:squad] => group }, effective_on: Date.current)
          structure.move_unit(@org[:platform], @org[:checkout], conversion: { @org[:team] => group }, effective_on: Date.current)
        end
        visit edit_tenant_org_unit_path(@org[:platform])
        assert_selector "#org-graph-drawer-title", text: "Platform"

        select "Engineering", from: "org-unit-parent"
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_text "takes it out of Checkout's structure into the organisation's structure"
        assert_equal "Team", find("select[name='conversion[#{group}]']").find("option[selected]").text
        assert_no_sideways_overflow
        screenshot("move_out_step_#{viewport}")

        click_button_with_js_fallback "Move Platform", expect_text: "Moved Platform into the organisation's structure. Its type is now Team."
        assert_equal [ @org[:engineering], @org[:team] ], overview.unit(@org[:platform]).then { [ it.parent_id, it.level_id ] }
      end

      should "move a unit out of a structure to the top of the organisation's (#521)" do
        group = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          tenant_user = TenantUser.find_by!(user: @admin_user)
          OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
                                           .declare_structure(@org[:checkout],
                                                              levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                              conversion: { @org[:squad] => group }, effective_on: Date.current)
        end
        visit edit_tenant_org_unit_path(@org[:payments])
        assert_selector "#org-graph-drawer-title", text: "Payments"

        select "None (at the top)", from: "org-unit-parent"
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_text "Moving Payments to the top of the organisation's structure takes it out of Checkout's structure"
        assert_equal "Squad", find("select[name='conversion[#{group}]']").find("option[selected]").text
        assert_no_sideways_overflow
        screenshot("move_to_top_step_#{viewport}")

        click_button_with_js_fallback "Move Payments", expect_text: "Moved Payments into the organisation's structure. Its type is now Squad."
        assert_equal [ nil, @org[:squad] ], overview.unit(@org[:payments]).then { [ it.parent_id, it.level_id ] }
      end

      # #494's worked example: a copy of the types in force, a unit moved into
      # it, and the tenant-wide type nothing holds any more removed.
      should "copy the structure in force, move a unit into it, and remove the tenant-wide type left behind" do
        visit edit_tenant_org_unit_path(@org[:checkout])
        click_link_with_js_fallback "Give it its own structure", expect_selector: "#org-unit-structure-copy"
        within("#org-unit-structure-copy") { assert_text "Department, Team, and Squad" }
        assert_no_sideways_overflow
        screenshot("copy_step_#{viewport}")
        click_button_with_js_fallback "Give Checkout its own structure", expect_selector: "#org-graph-levels-#{@org[:checkout]}"
        assert_equal [ %w[Department Team Squad], "Squad" ], [ own_types(:checkout), type_of(:payments) ]
        assert_not_equal @org[:squad], overview.unit(@org[:payments]).level_id

        visit edit_tenant_org_unit_path(@org[:platform])
        select "Checkout", from: "org-unit-parent"
        page.execute_script("document.getElementById('org-unit-parent').form.requestSubmit()")
        assert_selector "select[name='conversion[#{@org[:team]}]']"
        select "Squad", from: "conversion[#{@org[:team]}]"
        click_button_with_js_fallback "Move Platform", expect_text: "Moved Platform into Checkout's structure. Its type is now Squad."

        visit tenant_org_graph_settings_path
        click_button_with_js_fallback("org-graph-level-menu-#{@org[:squad]}", expect_selector: "#org-graph-level-remove-#{@org[:squad]}")
        click_button_with_js_fallback("org-graph-level-remove-#{@org[:squad]}", expect_selector: "#org-graph-remove-level-#{@org[:squad]}")
        click_button_with_js_fallback("org-graph-level-remove-confirm-#{@org[:squad]}", expect_text: "Squad is no longer a unit type.")
        assert_no_sideways_overflow
        screenshot("tenant_wide_type_removed_#{viewport}")

        assert_equal [ %w[Department Team], %w[Department Team Squad] ], [ top_types, own_types(:checkout) ]
        assert_equal [ "Team", "Squad", "Squad" ], %i[checkout platform payments].map { type_of(it) }
      end

      should "let Checkout's owner give it types from the Units view and shape them on its own page" do
        owner_user = FactoryBot.create(:user, password: "password123")
        ActsAsTenant.with_tenant(@tenant) do
          FactoryBot.create(:tenant_user, tenant: @tenant, user: owner_user, person: @org[:ada], role: :member)
          OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                           .add_unit_owner(@org[:checkout], @org[:ada].id, effective_on: Date.current)
        end
        Capybara.reset_sessions!
        resize_page_to(*size)
        sign_in_as(owner_user)

        visit edit_tenant_org_unit_path(@org[:checkout])
        within("#org-unit-structure") { assert_text "Its unit type comes from the organisation's structure." }
        click_link_with_js_fallback "Give it its own structure", expect_selector: "#org-unit-structure-copy"
        click_link_with_js_fallback "New types", expect_selector: "#org-unit-structure-permissive"
        js_fill_in "names[#{@org[:squad]}]", with: "Group"
        click_button_with_js_fallback "Give Checkout its own structure",
                                      expect_text: "Checkout has its own structure. Say here where each of its types can sit."
        assert_selector "h1", text: "The structure beneath Checkout"

        js_fill_in "Name of the new unit type", with: "Guild"
        click_button_with_js_fallback "Add a unit type", expect_text: "Guild is a unit type now."
        assert_current_path edit_tenant_org_structure_path(@org[:checkout])
        within("#org-graph-levels-#{@org[:checkout]}") { assert_text "Guild" }
        assert_no_selector "a", text: "Settings"
        assert_no_sideways_overflow
        screenshot("owner_structure_page_#{viewport}")

        assert_equal %w[Group Guild], own_types(:checkout)
      end
    end
  end
end
