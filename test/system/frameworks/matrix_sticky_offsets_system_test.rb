# frozen_string_literal: true

require "application_system_test_case"

# Pins the matrix's sticky geometry: an expanding row must land BELOW the
# sticky stack (matrix header + category band), whatever height that stack
# happens to be.
#
# The offsets used to be constants — `scroll-mt-20` (80 px) on the compact row
# and `top-[41px]` on the category band — both sized for the one-line
# code-badge header. In edit mode with <= 3 roles the header renders full level
# titles (each with a rename pencil) and measures ~113 px, so the capability
# name and its kebab landed underneath it: a real pointer click on the kebab
# hit the sticky `<th>`, and only a JS-dispatched click opened the menu
# (issue #382). `matrix_controller` now MEASURES both heights and publishes
# them as `--matrix-header-h` / `--matrix-category-h`.
#
# The role counts below are the two header shapes: 1 and 3 roles render full
# level titles (tall), 11 collapses to compact code badges (short).
class Frameworks::MatrixStickyOffsetsSystemTest < ApplicationSystemTestCase
  DESKTOP_SIZE = [ 1400, 1400 ].freeze
  MOBILE_SIZE = [ 375, 812 ].freeze
  # Pages short enough that a sticky header and band would fill most of the
  # grid (https://github.com/espaliahq/espalia/issues/849), so they scroll away with the content: a phone held upright
  # with the browser's chrome taking its share, and a phone on its side.
  SHORT_PHONE_SIZE = [ 375, 612 ].freeze
  LANDSCAPE_PHONE_SIZE = [ 812, 375 ].freeze
  # A short laptop window: as short as the upright phone, but wide, so the
  # stack keeps sticking.
  SHORT_LAPTOP_SIZE = [ 1366, 640 ].freeze

  ROLE_COUNT = 11
  LEVEL_COUNT = 3
  # The row under test must be able to reach the TOP of the scrollport, or
  # `scrollIntoView({ block: "start" })` runs out of scroll and parks it
  # harmlessly mid-pane — which is how a first cut of this test passed against
  # the very geometry it exists to catch. So: enough rows below the target that
  # a full top-alignment is satisfiable (`maxedOut` is asserted false), and
  # enough above it that the expand scrolls at all (`scrolled` is asserted > 0).
  CAPABILITY_COUNT = 30
  TARGET_ROW_INDEX = 5
  ROW_KEBAB = "button[aria-label='Capability actions']"

  # Everything the sticky assertions need, read in one round trip: where the
  # capability's name line sits, where the sticky stack ends, and — the same
  # question a real pointer click asks — what is actually on top at the name's
  # and the kebab's own coordinates.
  GEOMETRY_PROBE_JS = <<~JS
    (() => {
      const row = document.querySelector(arguments[0]);
      if (!row) return null;

      // The sticky boxes are the header CELLS and the band's own <tr> — a
      // `<thead>` reports its normal-flow position, hundreds of pixels off
      // once the grid is scrolled.
      const headerCell = document.querySelector("thead th");
      const band = row.closest("tbody")
        .querySelector("tr[data-matrix-target='categoryHeader']");
      const line = row.querySelector(".mx-line");
      const kebab = row.querySelector(arguments[1]);
      if (!headerCell || !line) return null;

      const stackBottom = Math.max(
        headerCell.getBoundingClientRect().bottom,
        band ? band.getBoundingClientRect().bottom : 0
      );
      const topmostAt = (rect) => {
        const el = document.elementFromPoint(
          Math.round(rect.left + Math.min(rect.width / 2, 24)),
          Math.round(rect.top + rect.height / 2)
        );
        if (!el) return "nothing";
        if (row.contains(el)) return "row";
        // Name what actually answered, so a failure points at the covering
        // element rather than at a bare tag name.
        const closestId = el.closest("[id]");
        return el.tagName.toLowerCase() + (closestId ? ` in #${closestId.id}` : "");
      };

      const container = document.querySelector("[data-matrix-target='scrollContainer']");
      const maxScroll = container ? container.scrollHeight - container.clientHeight : 0;
      return {
        containerTop: container ? Math.round(container.getBoundingClientRect().top) : 0,
        headerHeight: Math.round(headerCell.getBoundingClientRect().height),
        maxedOut: container ? Math.abs(container.scrollTop - maxScroll) < 2 : true,
        nameTop: Math.round(line.getBoundingClientRect().top),
        stackBottom: Math.round(stackBottom),
        onTopOfName: topmostAt(line.getBoundingClientRect()),
        onTopOfKebab: kebab ? topmostAt(kebab.getBoundingClientRect()) : "missing",
        scrolled: container ? Math.round(container.scrollTop) : 0
      };
    })()
  JS

  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)

      handler = Frameworks::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      handler.create_framework(@framework_id, "Sticky Offsets Framework")

      # ~150 commands: one batch, one aggregate load, one snapshot write.
      handler.batch(@framework_id) { seed_framework(handler) }
      handler.publish_version(@framework_id, "test")
    end

    sign_in_as(@admin_user)
  end

  # Both header shapes × both viewports, in one test each: the geometry probe
  # and the real pointer click are two readings of the same landing.
  [
    { name: "desktop", size: DESKTOP_SIZE },
    { name: "mobile", size: MOBILE_SIZE }
  ].each do |viewport|
    [ 1, 3, ROLE_COUNT ].each do |role_count|
      context "with #{role_count} role(s) selected in edit mode on #{viewport[:name]}" do
        setup do
          resize_page_to(*viewport[:size])
          visit edit_framework_path(@framework_id, roles: @role_ids.first(role_count))
          assert_text "Edit mode"
          assert_context_pane_collapsed if viewport[:name] == "mobile"
        end

        should "land the expanded row's name and kebab clear of the sticky stack, clickable" do
          expand_matrix_row(target_row_selector)

          geometry = settled_geometry

          assert_operator geometry["scrolled"], :>, 0,
                          "the expand did not scroll — nothing was at risk of hiding under the header"
          assert_equal false, geometry["maxedOut"],
                       "the grid ran out of scroll, so the row could not be aligned to the top — " \
                       "the arrangement, not the geometry, is what would be under test"
          assert_operator geometry["nameTop"], :>=, geometry["stackBottom"],
                          "the capability name sits #{geometry['stackBottom'] - geometry['nameTop']}px " \
                          "under the sticky stack (header measured #{geometry['headerHeight']}px)"
          assert_equal "row", geometry["onTopOfName"],
                       "a click at the capability name would land on <#{geometry['onTopOfName']}>"
          assert_equal "row", geometry["onTopOfKebab"],
                       "a click at the row kebab would land on <#{geometry['onTopOfKebab']}>"

          click_row_kebab_for_real

          assert_selector "[data-explorer-menu][role='menu']"
        end
      end
    end
  end

  # On a short phone page the sticky stack would leave the grid a sliver, so
  # the header and band scroll away with the content. The capability column
  # still sticks to the left edge, and an expanded row still lands in view.
  [ 3, ROLE_COUNT ].each do |role_count|
    context "with #{role_count} roles selected in edit mode on a short phone page" do
      setup do
        resize_page_to(*SHORT_PHONE_SIZE)
        visit edit_framework_path(@framework_id, roles: @role_ids.first(role_count))
        assert_text "Edit mode"
        assert_context_pane_collapsed
      end

      should "scroll the level header and category band away with the grid" do
        assert_sticky_stack_scrolls_away
      end

      should "keep the capability column stuck to the left edge" do
        offset = page.evaluate_script(<<~JS, target_row_selector)
          (() => {
            const container = document.querySelector("[data-matrix-target='scrollContainer']");
            container.scrollLeft = 200;
            const cell = document.querySelector(arguments[0]).querySelector("td");
            return Math.round(cell.getBoundingClientRect().left - container.getBoundingClientRect().left);
          })()
        JS

        assert_equal 0, offset, "the capability column moved #{offset}px off the left edge"
      end

      should "land the expanded row's name and kebab in view, clickable" do
        expand_matrix_row(target_row_selector)

        geometry = settled_geometry

        assert_operator geometry["scrolled"], :>, 0, "the expand did not scroll"
        assert_equal false, geometry["maxedOut"],
                     "the grid ran out of scroll, so the row could not be aligned to the top"
        # With nothing stuck above it the row keeps only an 8px margin, so its
        # name lands just under the top of the grid, not a header's height down.
        name_offset = geometry["nameTop"] - geometry["containerTop"]
        assert_operator name_offset, :>=, 0,
                        "the capability name sits #{-name_offset}px above the top of the grid"
        assert_operator name_offset, :<=, 40,
                        "the capability name sits #{name_offset}px down the grid, as if under a sticky stack"
        assert_equal "row", geometry["onTopOfName"],
                     "a click at the capability name would land on <#{geometry['onTopOfName']}>"
        assert_equal "row", geometry["onTopOfKebab"],
                     "a click at the row kebab would land on <#{geometry['onTopOfKebab']}>"

        click_row_kebab_for_real

        assert_selector "[data-explorer-menu][role='menu']"
      end
    end
  end

  context "on a phone held sideways" do
    setup do
      resize_page_to(*LANDSCAPE_PHONE_SIZE)
      visit edit_framework_path(@framework_id, roles: @role_ids.first(3))
      assert_text "Edit mode"
    end

    should "scroll the level header and category band away with the grid" do
      assert_sticky_stack_scrolls_away
    end
  end

  context "in a short laptop window" do
    setup do
      resize_page_to(*SHORT_LAPTOP_SIZE)
      visit edit_framework_path(@framework_id, roles: @role_ids.first(3))
      assert_text "Edit mode"
    end

    should "keep the level header and category band stuck to the top of the grid" do
      overlap = sticky_stack_overlap_after_scroll

      assert_operator overlap["header"], :>, 0, "the level header scrolled away"
      assert_operator overlap["band"], :>, overlap["header"], "the category band scrolled away"
    end
  end

  # Header height varies with the role selection, not the viewport, so this
  # sweeps the shapes at one size.
  context "the category band, at every header height" do
    setup { resize_page_to(*DESKTOP_SIZE) }

    [ 1, 3, ROLE_COUNT ].each do |role_count|
      should "stick immediately below the matrix header with #{role_count} role(s)" do
        visit edit_framework_path(@framework_id, roles: @role_ids.first(role_count))
        assert_text "Edit mode"

        gap = page.evaluate_script(<<~JS)
          (() => {
            const container = document.querySelector("[data-matrix-target='scrollContainer']");
            container.scrollTop = 400;
            const headerCell = document.querySelector("thead th");
            const band = document.querySelector("tr[data-matrix-target='categoryHeader']");
            return Math.round(
              band.getBoundingClientRect().top - headerCell.getBoundingClientRect().bottom
            );
          })()
        JS

        # Flush against the header: never negative (sliding underneath is the
        # `top-[41px]` bug) and never floating free of it.
        assert_operator gap, :>=, 0, "the category band is #{-gap}px under the matrix header"
        assert_operator gap, :<=, 2, "the category band floats #{gap}px below the matrix header"
      end
    end
  end

  # The variables describe the grid on screen. A search that filters every
  # capability out leaves no table to measure, and keeping the last grid's
  # numbers makes them mean "the most recent non-empty render" instead.
  context "when a search leaves no grid to measure" do
    setup do
      resize_page_to(*DESKTOP_SIZE)
      visit edit_framework_path(@framework_id, roles: @role_ids.first(1))
      assert_text "Edit mode"
    end

    should "drop the measured sticky variables, falling back to the CSS defaults" do
      assert_operator measured_sticky_variables.compact_blank.size, :==, 2,
                      "expected both variables to be measured before the search"

      # By selector, not by label: the filter box carries an `aria-label` and no
      # `<label>`/name/id, and Capybara's field locator does not read ARIA.
      js_fill_in "[data-framework-search-target='input']", with: "zzz-matches-nothing"
      assert_text "No capabilities match"

      assert_empty measured_sticky_variables.compact_blank,
                   "the previous grid's spacing outlived the grid it described"
    end
  end

  private

  # How far the header cell and the category band reach down into the grid
  # once it has scrolled past both: zero or less means they scrolled away.
  def sticky_stack_overlap_after_scroll
    page.evaluate_script(<<~JS)
      (() => {
        const container = document.querySelector("[data-matrix-target='scrollContainer']");
        container.scrollTop = 400;
        const top = container.getBoundingClientRect().top;
        const headerCell = document.querySelector("thead th");
        // The fixture has one category, so its band is the one in view.
        const band = document.querySelector("tr[data-matrix-target='categoryHeader']");
        return {
          scrolled: Math.round(container.scrollTop),
          header: Math.round(headerCell.getBoundingClientRect().bottom - top),
          band: Math.round(band.getBoundingClientRect().bottom - top)
        };
      })()
    JS
    .tap do |overlap|
      assert_equal 400, overlap["scrolled"],
                   "the grid scrolled #{overlap['scrolled']}px, so the stack was never put to the test"
    end
  end

  def assert_sticky_stack_scrolls_away
    overlap = sticky_stack_overlap_after_scroll

    assert_operator overlap["header"], :<=, 0,
                    "the level header still covers #{overlap['header']}px of the grid"
    assert_operator overlap["band"], :<=, 0,
                    "the category band still covers #{overlap['band']}px of the grid"
  end

  def measured_sticky_variables
    page.evaluate_script(<<~JS)
      (() => {
        const root = document.querySelector("[data-controller~='matrix']");
        return [ "--matrix-header-h", "--matrix-category-h" ]
          .map((name) => root.style.getPropertyValue(name).trim());
      })()
    JS
  end

  def seed_framework(handler)
    family_id = SecureRandom.uuid_v7
    handler.add_role_family(@framework_id, family_id, "Engineering", department: "Technology")

    @role_ids = Array.new(ROLE_COUNT) do |index|
      role_id = SecureRandom.uuid_v7
      handler.add_role(@framework_id, role_id, family_id,
                       "Software Engineer #{index + 1}", "E#{index + 1}", "ic")
      LEVEL_COUNT.times do |level|
        handler.add_level(@framework_id, SecureRandom.uuid_v7, role_id, level + 1,
                          "Engineer grade #{level + 1}", "E#{index + 1}L#{level + 1}",
                          is_entry: level.zero?)
      end
      role_id
    end

    category_id = SecureRandom.uuid_v7
    handler.add_capability_category(@framework_id, category_id, "Thinking", ordinal: 1,
                                    description: "How we reason about problems")

    @capability_ids = Array.new(CAPABILITY_COUNT) do |index|
      seed_capability(handler, category_id, index)
    end
  end

  def seed_capability(handler, category_id, index)
    cap_id = SecureRandom.uuid_v7
    handler.add_capability(@framework_id, cap_id, SecureRandom.uuid_v7, category_id,
                           "Capability #{index + 1}")
    # The first role only: every selection under test starts from it, so one
    # binding keeps all CAPABILITY_COUNT rows in scope for 1, 3 and 11 roles
    # without paying for CAPABILITY_COUNT x ROLE_COUNT binding events.
    handler.create_capability_role_binding(@framework_id, SecureRandom.uuid_v7, cap_id,
                                           @role_ids.first)
    LEVEL_COUNT.times do |level|
      handler.set_behavioural_expectation(
        @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7, cap_id, level + 1,
        "Anticipates downstream effects at level #{level + 1}"
      )
    end
    cap_id
  end

  # The ONE place a real pointer click is the behaviour under test: a
  # JS-dispatched click bypasses hit testing entirely, so it cannot see the row
  # sitting under the sticky header — which is the bug (#382). The hover comes
  # first because the kebab is `opacity: 0` until its cluster is revealed, and
  # Selenium refuses to click an element it considers not displayed.
  def click_row_kebab_for_real
    reveal_row_kebab
    # rubocop:disable SystemTests/FlakeProneClick
    find(target_row_selector).find(ROW_KEBAB).click
    # rubocop:enable SystemTests/FlakeProneClick
  end

  # A busy runner can lose the row's `:hover`, or re-render the row so Capybara
  # reloads an unhovered one, and the kebab is hidden again; a lost hover never
  # comes back by waiting (espaliahq/espalia#21), so park and hover until it shows.
  def reveal_row_kebab
    3.times do
      row = find(target_row_selector)
      park_and_hover(row)
      return if row.has_selector?(ROW_KEBAB, wait: 2)
    end
    flunk "the row's kebab stayed hidden through three hovers"
  end

  def park_and_hover(row)
    row.hover
    # Selenium scrolls an element into view before acting on it, aligned to the
    # BOTTOM of the scrollport — so hovering a tall `<tr>` drags its top (where
    # the kebab is) back up under the sticky header. That is test machinery, not
    # user behaviour: a real pointer hover scrolls nothing. Restore the resting
    # position before the click, through the very mechanism under test —
    # `scrollIntoView({ block: "start" })` honours the row's `scroll-margin-top`,
    # which is the measured `--matrix-header-h` + `--matrix-category-h`. A wrong
    # measurement still parks the kebab under the header and still fails here.
    # (It only started mattering once the explorer stopped guessing its own
    # height: on a phone the scrollport is the leftover viewport, #384, which is
    # shorter than a tall 11-role row.)
    page.execute_script("arguments[0].scrollIntoView({ block: 'start' });", row)
    # The scroll leaves the pointer over a row further down, and once Chrome
    # recomputes `:hover` this row's kebab is `opacity: 0` again, so hover once
    # more where the row now rests.
    row.find("td", match: :first).hover
  end

  # The activity pane used to be an inline `w-80` sibling at 375 px, leaving the
  # grid a ~40 px sliver that swallowed every probe — this helper clicked it
  # shut first. Since #384 the pane is a slide-over that starts closed below
  # `lg`, so the collapse is the page's own doing; all that is left is to state
  # the precondition the vertical geometry below is measured under.
  def assert_context_pane_collapsed
    wait_for_stimulus "framework-explorer"
    assert_no_selector "[data-framework-explorer-target='contextPane']", visible: true
  end

  # A row with rows both above it (so expanding scrolls) and enough below it
  # (so the scroll can actually put it at the top of the scrollport).
  def target_row_selector
    "#capability-row-#{@capability_ids[TARGET_ROW_INDEX]}"
  end

  # The expand kicks off a smooth scroll and, once it settles, a guard pass that
  # nudges the row out from under the stack. Poll until the geometry stops
  # moving rather than guessing at a duration.
  def settled_geometry
    deadline = Time.current + Capybara.default_max_wait_time
    previous = nil
    geometry = nil

    loop do
      geometry = page.evaluate_script(GEOMETRY_PROBE_JS, target_row_selector, ROW_KEBAB)
      return geometry if geometry && geometry == previous && geometry["scrolled"].positive?
      break if Time.current > deadline

      previous = geometry
      sleep 0.15
    end

    geometry
  end
end
