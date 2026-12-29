# frozen_string_literal: true

require "application_system_test_case"

# The Org Graph settings screen (#126), a panel at a time, at both widths.
class OrgGraphSettingsSystemTest < ApplicationSystemTestCase
  CENTRE = Hris::Field.new(id: "work.customColumns.column_centre", name: "Cost centre code", kind: :text, category: "work", field_type: "text")
  SALARY = Hris::Field.new(id: "payroll.salary.base", name: "Base salary", kind: :text, category: "payroll", field_type: "currency")

  # Answers as a connected HiBob would, so nothing here reaches a real HRIS.
  FakeAdapter = Struct.new(:values) do
    include Hris::FieldRows

    def provider_name = "hibob"
    include Hris::SelectableField

    def catalogue_id(field_id) = field_id
    def field_catalogue = [ CENTRE, SALARY ]
    def read_field(_field_id, kind:, alongside: nil) = values
  end

  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      admin = FactoryBot.create(:person, tenant: @tenant, name: "Ada Admin")
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, person: admin, role: :admin)
      @member = FactoryBot.create(:person, tenant: @tenant, name: "Mo Member")
      FactoryBot.create(:tenant_user, tenant: @tenant, person: @member, role: :member)
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "at #{viewport}" do
      setup do
        resize_page_to(*size)
        sign_in_as(@admin_user)
      end

      should "reach the settings from the Units view" do
        visit tenant_org_graph_path
        assert_text "Units and who is in each"
        click_link_with_js_fallback("Settings", expect_text: "Org Graph settings")
        assert_no_sideways_overflow
      end

      should "add an editor and remove them again" do
        visit tenant_org_graph_settings_path
        within("#org-graph-editors") { assert_text "None yet." }

        select "Mo Member", from: "Person to make an editor"
        click_button_with_js_fallback("Add an editor", expect_text: "Mo Member may now edit the Org Graph.")
        within("#org-graph-editors") do
          assert_selector "li", text: "Mo Member"
          assert_selector "li", text: "Since #{@tenant.today.strftime('%-d %b %Y')}, added by Ada Admin"
        end
        assert_no_sideways_overflow
        scroll_to find("#org-graph-editors")
        screenshot("editors_#{viewport}")

        click_button_with_js_fallback("remove-editor-#{@member.id}", expect_text: "Mo Member may no longer edit the Org Graph.")
        within("#org-graph-editors") { assert_text "None yet." }
      end

      should "count the stale facts and change when a fact goes stale" do
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .record_person(@member.id, provider: "espalia", effective_on: Date.current, employment_status: "employed",
                                       title: "Engineer")
          OrgFactAge.where(person_id: @member.id).update_all(checked_at: 45.days.ago)
        end

        visit tenant_org_graph_settings_path
        within("#org-graph-freshness") { assert_text "No fact is stale." }

        select "30 days", from: "Stale after"
        click_button_with_js_fallback("org-graph-freshness-save", expect_text: "A fact now counts as stale after 30 days.")
        within("#org-graph-freshness") do
          assert_text "1 fact is stale:"
          assert_text "Title: 1"
          assert_select "Stale after", selected: "30 days"
        end
        assert_no_sideways_overflow
        screenshot("freshness_#{viewport}")
      end

      should "set the retention period, count who is due, and turn the schedule on and off" do
        ActsAsTenant.with_tenant(@tenant) do
          leaver = FactoryBot.create(:person, tenant: @tenant, name: "Lee Leaver")
          handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          handler.sync_person(leaver.id, provider: "espalia", effective_on: "2020-01-01", employment_status: "employed")
          handler.sync_person(leaver.id, provider: "espalia", effective_on: "2020-01-01", employment_status: "left",
                                         left_on: 2.years.ago.to_date)
        end

        visit tenant_org_graph_settings_path
        within("#org-graph-forgetting") { assert_text "Nobody reaches their date today." }

        select "1 year", from: "Forget leavers after"
        click_button_with_js_fallback("org-graph-retention-save",
                                      expect_text: "Leavers are now forgotten 1 year after they leave.")
        assert_selector "turbo-frame#org-graph-forgetting-due[complete]", visible: :all
        within("#org-graph-forgetting") { assert_text "1 person reaches their date today" }
        assert_no_sideways_overflow
        screenshot("forgetting_due_#{viewport}")

        click_button_with_js_fallback("org-graph-forgetting-on", expect_text: "Scheduled forgetting is on.")
        within("#org-graph-forgetting") do
          assert_text "when Ada Admin turned it on. Each leaver is forgotten once their date comes."
        end
        page.scroll_to(find("#org-graph-forgetting"))
        screenshot("forgetting_on_#{viewport}")

        click_button_with_js_fallback("org-graph-forgetting-off", expect_text: "Scheduled forgetting is off.")
        assert_selector "turbo-frame#org-graph-forgetting-due[complete]", visible: :all
      end

      should "say how many of those due had their leaving date moved earlier in Espalia" do
        ActsAsTenant.with_tenant(@tenant) do
          handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          { "Lee Leaver" => 2.years.ago.to_date, "Moe Moved" => 6.months.ago.to_date }.each do |name, left_on|
            leaver = FactoryBot.create(:person, tenant: @tenant, name:)
            handler.sync_person(leaver.id, provider: "espalia", effective_on: "2020-01-01", employment_status: "employed")
            handler.sync_person(leaver.id, provider: "espalia", effective_on: left_on, employment_status: "left", left_on:)
            next unless name == "Moe Moved"

            handler.sync_person(leaver.id, provider: "espalia", effective_on: Date.current, employment_status: "left",
                                           left_on: 3.years.ago.to_date)
          end
        end

        visit tenant_org_graph_settings_path
        select "1 year", from: "Forget leavers after"
        click_button_with_js_fallback("org-graph-retention-save",
                                      expect_text: "Leavers are now forgotten 1 year after they leave.")
        assert_selector "turbo-frame#org-graph-forgetting-due[complete]", visible: :all
        within("#org-graph-forgetting") do
          assert_text "2 people reach their date today"
          assert_text "1 of them had their leaving date moved earlier in Espalia. Check those dates before turning this on."
          assert_no_text "Moe Moved"
        end
        assert_no_sideways_overflow
        page.scroll_to(find("#org-graph-forgetting"))
        screenshot("forgetting_moved_earlier_#{viewport}")
      end

      should "move a fact to the HRIS, preview a field and read it from there" do
        connect_hibob
        adapter = FakeAdapter.new({ "hb-1" => Hris::FieldValue.new(state: :value, id: nil, label: "CC-7") })

        Hris::BaseAdapter.stub(:for, adapter) do
          visit tenant_org_graph_settings_path
          within("#org-graph-fact-cost_centre") { assert_text "From Espalia" }

          select "HiBob", from: "Source of cost centre"
          click_button_with_js_fallback("org-graph-fact-save-cost_centre", expect_text: "Cost centre now comes from HiBob.")
          assert_selector "turbo-frame#org-graph-field-cost_centre[complete]", visible: :all

          select "Cost centre code", from: "HRIS field for the cost centre"
          click_button_with_js_fallback("org-graph-field-preview-cost_centre", expect_text: "Cost centre code as the cost centre")
          assert_no_sideways_overflow
          screenshot("fact_field_preview_#{viewport}")

          click_button_with_js_fallback("org-graph-field-use-cost_centre", expect_text: "the HiBob field you chose")
          assert_selector "turbo-frame#org-graph-field-cost_centre[complete]", visible: :all
          within("#org-graph-fact-cost_centre") { assert_select "HRIS field for the cost centre", selected: "Cost centre code (in use)" }
        end
      end

      should "keep a stored fact field the sync leaves out, selected and marked so" do
        connect_hibob
        ActsAsTenant.with_tenant(@tenant) do
          OrgFactProvider.create!(fact: "cost_centre", provider: "hibob", effective_on: Date.current, fields: { "cost_centre" => SALARY.id })
        end

        Hris::BaseAdapter.stub(:for, FakeAdapter.new({})) do
          visit tenant_org_graph_settings_path
          assert_selector "turbo-frame#org-graph-field-cost_centre[complete]", visible: :all
          within("#org-graph-fact-cost_centre") do
            assert_select "HRIS field for the cost centre", selected: "Base salary (in use, left out by the sync)",
                                                            options: [ "Choose a field", "Base salary (in use, left out by the sync)", "Cost centre code" ]
          end
          assert_no_sideways_overflow
          screenshot("fact_field_left_out_#{viewport}")
        end
      end

      should "read an empty level from an HRIS field and hold it in Espalia again" do
        connect_hibob
        tribe_id = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .define_taxonomy([ { level_id: tribe_id, name: "Tribe" } ], effective_on: Date.current)
        end
        adapter = FakeAdapter.new({ "hb-1" => Hris::FieldValue.new(state: :value, id: "7", label: "Payments") })

        Hris::BaseAdapter.stub(:for, adapter) do
          visit tenant_org_graph_settings_path
          assert_selector "turbo-frame#org-graph-field-level-#{tribe_id}[complete]", visible: :all

          select "Cost centre code", from: "HRIS field for Tribe"
          click_button_with_js_fallback("org-graph-field-preview-level-#{tribe_id}", expect_text: "Cost centre code as the unit type")
          within("#org-graph-level-#{tribe_id}") { assert_text(/Payments\s*1 person/) }
          assert_no_sideways_overflow
          screenshot("level_field_preview_#{viewport}")

          click_button_with_js_fallback("org-graph-field-use-level-#{tribe_id}", expect_text: "Tribe is now read from the HiBob field you chose.")
          within("#org-graph-level-#{tribe_id}") { assert_text "Comes from HiBob · 0 units" }

          click_button_with_js_fallback("org-graph-level-espalia-#{tribe_id}", expect_text: "Tribe now comes from Espalia.")
          within("#org-graph-level-#{tribe_id}") { assert_text "Managed here · 0 units" }
        end
      end

      should "compare a level with units against an HRIS field, hand it over, and hand it back" do
        connect_hibob
        squad_id = SecureRandom.uuid_v7
        payments = SecureRandom.uuid_v7
        legacy = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
          structure.define_taxonomy([ { level_id: squad_id, name: "Squad" } ], effective_on: "2026-01-01")
          structure.create_unit(payments, "Payments", level_id: squad_id, effective_on: "2026-01-01")
          structure.create_unit(legacy, "Legacy", level_id: squad_id, effective_on: "2026-01-01")
          people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          people.record_person(@member.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
          people.set_membership(@member.id, payments, provider: "espalia", effective_on: "2026-11-01")
        end
        adapter = FakeAdapter.new({ "hb-1" => Hris::FieldValue.new(state: :value, id: nil, label: "Payments") })

        Hris::BaseAdapter.stub(:for, adapter) do
          visit tenant_org_graph_settings_path
          assert_selector "turbo-frame#org-graph-handover-frame-#{squad_id}[complete]", visible: :all

          within("#org-graph-handover") { select "Cost centre code", from: "HRIS field to hand Squad to" }
          click_button_with_js_fallback("org-graph-handover-compare-#{squad_id}", expect_text: "Call for Payments")
          assert_select "Call for Payments", selected: "Payments · 1 person"

          select "Retire it", from: "Call for Legacy"
          click_button_with_js_fallback("org-graph-handover-compare-#{squad_id}", expect_text: "With these calls")
          assert_no_sideways_overflow
          scroll_to find("#org-graph-handover-summary-#{squad_id}")
          screenshot("handover_compared_#{viewport}")

          click_button_with_js_fallback("org-graph-hand-over-#{squad_id}",
                                        expect_text: "Squad now comes from HiBob, and its memberships follow the HRIS.")
          assert_selector "turbo-frame#org-graph-handover-frame-#{squad_id}[complete]", visible: :all
          within("#org-graph-handover") { assert_text "HiBob supplies Squad: 1 unit and 1 membership." }
          scroll_to find("#org-graph-handover")
          screenshot("handback_#{viewport}")

          click_button_with_js_fallback("org-graph-hand-back-#{squad_id}",
                                        expect_text: "Squad now comes from Espalia. Its units and memberships stay as they are.")
        end
      end

      should "add a unit type and say where it can sit, naming the units a narrower list would strand" do
        squad_id = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.define_taxonomy([ { level_id: squad_id, name: "Squad" } ], effective_on: "2026-01-01")
          structure.create_unit(SecureRandom.uuid_v7, "Payments", level_id: squad_id, effective_on: "2026-01-01")
        end
        visit tenant_org_graph_settings_path
        assert_no_selector "[id^='org-graph-level-up-'], [id^='org-graph-level-down-']"

        js_fill_in "Name of the new unit type", with: "Guild"
        click_button_with_js_fallback("Add a unit type", expect_text: "Guild is a unit type now.")
        assert_equal %w[Squad Guild], level_names
        guild_id = ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.find_by!(name: "Guild").id }
        within("#org-graph-level-rules-#{guild_id}") do
          assert_selector "#org-graph-level-#{guild_id}-under-#{squad_id}:checked"
          assert_selector "#org-graph-level-top-#{guild_id}:checked"
        end
        assert_no_sideways_overflow
        screenshot("unit_type_added_#{viewport}")

        js_set_checkbox("org-graph-level-#{squad_id}-under-#{guild_id}", checked: true)
        js_set_checkbox("org-graph-level-top-#{squad_id}", checked: false)
        click_button_with_js_fallback("org-graph-level-rules-save-#{squad_id}",
                                      expect_text: "Squad's place did not change: These units wouldn't fit this structure")
        assert_text "Payments"
        assert_selector "#org-graph-level-top-#{squad_id}:checked"
        screenshot("unit_type_refused_#{viewport}")

        js_set_checkbox("org-graph-level-top-#{guild_id}", checked: false)
        js_set_checkbox("org-graph-level-#{guild_id}-under-#{guild_id}", checked: true)
        click_button_with_js_fallback("org-graph-level-rules-save-#{guild_id}", expect_text: "Saved where Guild can sit.")
        assert_no_selector "#org-graph-level-top-#{guild_id}:checked"
        assert_selector "#org-graph-level-#{guild_id}-under-#{guild_id}:checked"
        assert_no_stolen_taps
        assert_no_sideways_overflow
        screenshot("unit_type_saved_#{viewport}")
      end

      should "give a unit's own structure a panel of its own, and land back on it after a change" do
        squad_id = SecureRandom.uuid_v7
        pod_id = SecureRandom.uuid_v7
        payments = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.define_taxonomy([ { level_id: squad_id, name: "Squad" } ], effective_on: "2026-01-01")
          structure.create_unit(payments, "Payments", level_id: squad_id, effective_on: "2026-01-01")
          tenant_user = TenantUser.find_by!(user: @admin_user)
          OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: tenant_user.person))
                                           .declare_structure(payments, levels: [ { level_id: pod_id, name: "Pod", top: true } ],
                                                                        conversion: {}, effective_on: Date.current)
        end
        visit tenant_org_graph_settings_path

        within("#org-graph-levels-#{payments}") do
          assert_selector "h2", text: "Unit types beneath Payments"
          assert_text "Can sit directly under Payments"
        end
        js_fill_in "org-graph-new-level-#{payments}", with: "Guild"
        click_button_with_js_fallback("org-graph-new-level-#{payments}-add", expect_text: "Guild is a unit type now.")
        within("#org-graph-levels-#{payments}") { assert_text "Guild" }
        within("#org-graph-levels") { assert_no_text "Guild" }
        assert_equal "#org-graph-levels-#{payments}", page.evaluate_script("window.location.hash")
        assert_equal %w[Squad], level_names
        assert_no_stolen_taps
        assert_no_sideways_overflow
        screenshot("own_structure_panel_#{viewport}")
      end

      should "remove a unit type no unit holds from today, though one held it before, after asking" do
        squad_id = SecureRandom.uuid_v7
        guild_id = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.define_taxonomy([ { level_id: squad_id, name: "Squad" }, { level_id: guild_id, name: "Guild" } ],
                                    effective_on: "2026-01-01")
          structure.create_unit(SecureRandom.uuid_v7, "Payments", level_id: squad_id, effective_on: "2026-01-01")
          atlas = SecureRandom.uuid_v7
          structure.create_unit(atlas, "Atlas", level_id: guild_id, effective_on: "2026-01-01")
          structure.retire_unit(atlas, effective_on: "2026-02-01")
        end
        visit tenant_org_graph_settings_path

        within("#org-graph-level-#{guild_id}") { assert_text "held Atlas" }
        assert_no_selector "#org-graph-level-menu-#{squad_id}"
        click_button_with_js_fallback("org-graph-level-menu-#{guild_id}", expect_selector: "#org-graph-level-remove-#{guild_id}")
        click_button_with_js_fallback("org-graph-level-remove-#{guild_id}",
                                      expect_text: "No unit is a Guild from today on, so nothing else changes. Earlier dates still show it.")
        within("#org-graph-remove-level-#{guild_id}") do
          assert_text "No unit is a Guild from today on, so nothing else changes. Earlier dates still show it."
          screenshot("level_remove_asked_#{viewport}")
        end
        click_button_with_js_fallback("org-graph-level-remove-confirm-#{guild_id}", expect_text: "Guild is no longer a unit type.")
        assert_equal %w[Squad], level_names
        assert_no_sideways_overflow
        screenshot("level_removed_#{viewport}")
      end

      should "say plainly when forgetting has no key" do
        OrgGraph::Forgetting.stub(:key, nil) do
          visit tenant_org_graph_settings_path
          within("#org-graph-forgetting") do
            assert_text "Forgetting isn't set up"
            assert_no_button "Turn on scheduled forgetting"
          end
          screenshot("forgetting_no_key_#{viewport}")
        end
      end
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "as an Org Graph editor at #{viewport}" do
      setup do
        editor_user = FactoryBot.create(:user)
        ActsAsTenant.with_tenant(@tenant) do
          editor = FactoryBot.create(:tenant_user, tenant: @tenant, user: editor_user, role: :member,
                                                   person: FactoryBot.create(:person, tenant: @tenant, name: "Eve Editor"))
          AccountGrants::CommandHandler.new.add(:org_graph_editor, editor)
        end
        resize_page_to(*size)
        sign_in_as(editor_user)
      end

      should "reach the settings from the Units view, change freshness, and see none of an admin's panels" do
        visit tenant_org_graph_path
        assert_text "Units and who is in each"
        click_link_with_js_fallback("Settings", expect_text: "Stale after")
        assert_selector "h1", text: "Org Graph settings"
        assert_no_selector "aside[aria-label='Tenant administration sections']"
        %w[sources handover editors forgetting].each { assert_no_selector "#org-graph-#{it}" }
        assert_selector "#org-graph-levels"

        select "30 days", from: "Stale after"
        click_button_with_js_fallback("org-graph-freshness-save", expect_text: "A fact now counts as stale after 30 days.")
        assert_no_sideways_overflow
        screenshot("editor_settings_#{viewport}")
      end

      should "say a tenant admin chooses where an HRIS type is read from" do
        squad_id = SecureRandom.uuid_v7
        tribe_id = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          structure.define_taxonomy([ { level_id: tribe_id, name: "Tribe" }, { level_id: squad_id, name: "Squad" } ],
                                    effective_on: "2026-01-01")
          structure.set_level_provider(tribe_id, "hibob", field: CENTRE.id, effective_on: "2026-01-01")
        end

        visit tenant_org_graph_settings_path
        within("#org-graph-level-#{tribe_id}") { assert_text "A tenant admin chooses where this type is read from." }
        within("#org-graph-level-#{squad_id}") { assert_no_text "A tenant admin chooses" }
        assert_no_sideways_overflow
        scroll_to find("#org-graph-level-#{tribe_id}")
        screenshot("editor_admin_chooses_#{viewport}")
      end
    end
  end

  context "a level's menu at mobile" do
    setup do
      resize_page_to(*MOBILE_SIZE)
      sign_in_as(@admin_user)
      @guild_id = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .define_taxonomy([ { level_id: SecureRandom.uuid_v7, name: "Squad" }, { level_id: @guild_id, name: "Guild" } ],
                           effective_on: "2026-01-01")
      end
      visit tenant_org_graph_settings_path
      assert_selector "#org-graph-level-#{@guild_id} [data-controller~='dropdown'][data-connected]", visible: :all
    end

    # A scroll's event fires on the next frame, so a tap that scrolls the
    # kebab into view can open the menu before that scroll is reported (#199).
    should "stay open when a scroll made before it opened is reported after" do
      page.execute_script(<<~JS, "org-graph-level-menu-#{@guild_id}")
        window.scrollTo(0, 0);
        window.scrollBy(0, 40);
        document.getElementById(arguments[0]).click();
      JS
      assert_operator page.evaluate_script("window.scrollY"), :>, 0, "the page must scroll for this to test anything"

      assert_selector "#org-graph-level-remove-#{@guild_id}", visible: true
      page.evaluate_async_script("requestAnimationFrame(() => requestAnimationFrame(arguments[0]))")
      assert_selector "#org-graph-level-remove-#{@guild_id}", visible: true, wait: 0
    end

    should "close when the page scrolls after it opens" do
      click_button_with_js_fallback("org-graph-level-menu-#{@guild_id}", expect_selector: "#org-graph-level-remove-#{@guild_id}")
      before = page.evaluate_script("window.scrollY")
      page.execute_script("window.scrollTo(0, window.scrollY > 20 ? 0 : 40)")
      assert_not_equal before, page.evaluate_script("window.scrollY"), "the page must scroll for this to test anything"

      assert_no_selector "#org-graph-level-remove-#{@guild_id}", visible: true
    end
  end

  private

  def level_names = all("#org-graph-levels li[id^='org-graph-level-'] p.font-medium").map(&:text)

  def connect_hibob
    hibob = FactoryBot.build(:tenant, :with_hibob_config)
    @tenant.update!(hris_config: hibob.hris_config, hris_credentials: hibob.hris_credentials)
    ActsAsTenant.with_tenant(@tenant) { @member.update!(hris_source: "hibob", external_id: "hb-1") }
  end
end
