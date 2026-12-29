# frozen_string_literal: true

require "application_system_test_case"
require_relative "../support/inbox_test_notifier"

class NotificationsSystemTest < ApplicationSystemTestCase
  DESKTOP_SIZE = [ 1400, 1400 ].freeze
  MOBILE_SIZE  = [ 375, 812 ].freeze

  setup do
    @tenant = create(:tenant)
    @user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user, role: :member) }
    resize_page_to(*DESKTOP_SIZE)
    sign_in_as(@user)
  end

  def notify!(title:, **params)
    InboxTestNotifier.with(title: title, **params).deliver(@user)
  end

  should "show the bell with no badge when there are no notifications" do
    visit root_path
    assert_selector "turbo-frame#notification-bell button[aria-label='Notifications']"
    assert_no_selector "turbo-frame#notification-bell span", text: /\d/
  end

  should "surface a delivered notification in the inbox and clear it on read" do
    notify!(title: "Peer feedback", body: "Please add evidence", url: "/")

    visit notifications_path
    assert_text "Test: Peer feedback"
    assert_text "Please add evidence"

    # Bell shows the unread count after a fresh load.
    visit root_path
    assert_selector "turbo-frame#notification-bell span", text: "1"

    # Reading the notification (click navigates to its target) clears the badge.
    visit notifications_path
    click_button_with_js_fallback(
      "Test: Peer feedback",
      expect_selector: "turbo-frame#notification-bell button[aria-label='Notifications']"
    )
    assert_selector "turbo-frame#notification-bell button[aria-label='Notifications']"
    assert_no_selector "turbo-frame#notification-bell span", text: /\d/
  end

  context "a notification that arrives while a page is open" do
    should "show on the bell without a reload at desktop width" do
      assert_bell_updates_live
    end

    should "show on the bell without a reload at mobile width" do
      resize_page_to(*MOBILE_SIZE)
      assert_bell_updates_live
    end
  end

  context "a notification with no target" do
    setup do
      other = create(:tenant, name: "Elsewhere")
      ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, user: @user, role: :admin) }
      SoleAdminNotifier.with(tenant_id: other.id).deliver(@user)
    end

    should "mark it read and stay in the inbox at desktop width" do
      visit notifications_path
      screenshot("no_target_desktop")
      row = "main form[action='#{notification_path(@user.notifications.joins(:event).where(noticed_events: { type: 'SoleAdminNotifier' }).sole)}'] button"
      assert_equal "pointer", evaluate_script("getComputedStyle(document.querySelector(#{row.to_json})).cursor")
      click_button_with_js_fallback(
        "You're the only admin of Elsewhere",
        expect_selector: "main form button:not(.bg-info-subtle)"
      )

      assert_current_path notifications_path
      assert_no_selector "turbo-frame#notification-bell span", text: /\d/
    end

    should "mark it read and stay in the inbox at mobile width" do
      resize_page_to(*MOBILE_SIZE)
      visit notifications_path
      screenshot("no_target_mobile")
      click_button_with_js_fallback(
        "You're the only admin of Elsewhere",
        expect_selector: "main form button:not(.bg-info-subtle)"
      )

      assert_current_path notifications_path
      assert_no_selector "turbo-frame#notification-bell span", text: /\d/
    end

    should "mark it read from the bell and stay on the page at desktop width" do
      visit root_path
      open_dropdown(scope: "turbo-frame#notification-bell")
      click_selector_with_js_fallback(
        "turbo-frame#notification-bell form button",
        expect_selector: "turbo-frame#notification-bell [data-action='dropdown#toggle'][aria-expanded='false']"
      )

      assert_current_path root_path
      assert_no_selector "turbo-frame#notification-bell span", text: /\d/
    end

    should "mark it read from the bell and stay on the page at mobile width" do
      resize_page_to(*MOBILE_SIZE)
      visit root_path
      open_dropdown(scope: "turbo-frame#notification-bell")
      click_selector_with_js_fallback(
        "turbo-frame#notification-bell form button",
        expect_selector: "turbo-frame#notification-bell [data-action='dropdown#toggle'][aria-expanded='false']"
      )

      assert_current_path root_path
      assert_no_selector "turbo-frame#notification-bell span", text: /\d/
    end
  end

  should "mark all notifications read from the inbox" do
    notify!(title: "One")
    notify!(title: "Two")

    visit notifications_path
    assert_text "Test: One"
    # JS-dispatch the Turbo POST link so a starved CI event loop can't drop the
    # click (Turbo's data-turbo-method listener still intercepts el.click()).
    page.execute_script(
      "[...document.querySelectorAll('a')].find((a) => a.textContent.trim() === 'Mark all as read').click()"
    )
    # Once all are read the bulk link disappears.
    assert_no_selector "a", text: "Mark all as read"

    visit root_path
    assert_no_selector "turbo-frame#notification-bell span", text: /\d/
  end

  should "open a dropdown panel of recent notifications when the bell is clicked" do
    notify!(title: "Clickthrough")
    visit root_path

    open_dropdown(scope: "turbo-frame#notification-bell")
    within "turbo-frame#notification-bell" do
      assert_text "Test: Clickthrough"
      assert_link "View all notifications"
    end
  end

  should "link notification preferences from the bell panel's gear" do
    notify!(title: "Prefs entry point")
    visit root_path

    open_dropdown(scope: "turbo-frame#notification-bell")
    # Icon-only control — locate by aria-label; sync on text unique to the
    # preferences page (the panel header also says "Notifications").
    click_selector_with_js_fallback(
      "turbo-frame#notification-bell a[aria-label='Notification preferences']",
      expect_text: "Feedback requested from you"
    )

    assert_current_path settings_notifications_path
  end

  should "navigate to the full inbox via 'View all' (frame breaks out to _top)" do
    notify!(title: "Full list")
    visit root_path

    open_dropdown(scope: "turbo-frame#notification-bell")
    # "Notifications" appears in the bell panel too, and every page has an
    # h1. The bell's own mark-all reads "Mark all read", so the index's
    # longer "Mark all as read" is the one phrase only the destination has.
    click_selector_with_js_fallback(
      "turbo-frame#notification-bell a[href='#{notifications_path}']",
      expect_text: "Mark all as read"
    )

    assert_current_path notifications_path
    assert_text "Test: Full list"
  end

  should "show the bell on a mobile viewport" do
    resize_page_to(*MOBILE_SIZE)
    notify!(title: "Mobile")
    visit root_path
    assert_selector "turbo-frame#notification-bell span", text: "1"
  end

  should "link notification preferences from the mobile bell panel" do
    resize_page_to(*MOBILE_SIZE)
    notify!(title: "Mobile preferences")
    visit root_path

    open_dropdown(scope: "turbo-frame#notification-bell")
    click_selector_with_js_fallback(
      "turbo-frame#notification-bell a[aria-label='Notification preferences']",
      expect_text: "Feedback requested from you"
    )

    assert_current_path settings_notifications_path
  end

  should "keep the dropdown panel fully on-screen on a mobile viewport" do
    resize_page_to(*MOBILE_SIZE)
    notify!(title: "Mobile panel")
    visit root_path

    open_dropdown(scope: "turbo-frame#notification-bell")
    rect = page.evaluate_script(
      "document.querySelector(\"turbo-frame#notification-bell [data-dropdown-target='menu']\")" \
      ".getBoundingClientRect().toJSON()"
    )
    assert_operator rect["left"], :>=, 0, "panel clipped off the left viewport edge"
    assert_operator rect["right"], :<=, 375, "panel clipped off the right viewport edge"
  end

  context "notifications that arrive during the bell's first load (#1304)" do
    { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |width, size|
      should "show on the bell after one reload at #{width} width" do
        resize_page_to(*size)
        holding_first_bell_load do |wait_until_held, release|
          visit root_path
          wait_until_held.call
          count_bell_reloads
          assert_bell_listening

          2.times { notify!(title: "Peer feedback") }
          assert_selector "body[data-bell-signals='2']", visible: :all
          assert_no_selector "turbo-frame#notification-bell[complete]", visible: :all

          release.call
        end

        assert_selector "turbo-frame#notification-bell span", text: "2"
        assert_equal "1", evaluate_script("document.body.dataset.bellReloads")
      end

      should "show on the bell when the first load fails at #{width} width" do
        resize_page_to(*size)
        with_first_bell_fetch(:fail) do
          visit root_path
          assert_selector "turbo-frame#notification-bell[busy]", visible: :all
          assert_bell_listening

          notify!(title: "Peer feedback")
          assert_selector "body[data-bell-signals='1']", visible: :all
          execute_script("window.failBellLoad()")

          assert_selector "turbo-frame#notification-bell span", text: "1"
        end
      end

      should "show on the bell when the first load never answers at #{width} width" do
        resize_page_to(*size)
        with_first_bell_fetch(:stall) do
          visit root_path
          assert_selector "turbo-frame#notification-bell[busy]", visible: :all
          assert_bell_listening
          execute_script(<<~JS)
            document.querySelector("[data-controller='notifications-sync']").dataset.notificationsSyncStuckAfterValue = "300"
          JS

          notify!(title: "Peer feedback")

          assert_selector "turbo-frame#notification-bell span", text: "1"
        end
      end
    end
  end

  private

  def assert_bell_updates_live
    visit root_path
    assert_selector "turbo-frame#notification-bell[complete]", visible: :all
    assert_bell_listening
    assert_no_selector "turbo-frame#notification-bell span", text: /\d/

    notify!(title: "Peer feedback")

    assert_selector "turbo-frame#notification-bell span", text: "1"
  end

  # The cable subscription is open and the controller that reloads the bell
  # watches its signal, which it marks on body as each signal lands.
  def assert_bell_listening
    assert_selector "turbo-cable-stream-source[channel='Live::NotificationsChannel'][connected]", visible: :all
    wait_for_stimulus("notifications-sync")
    execute_script(<<~JS)
      const signal = document.getElementById("notifications-sync-signal")
      new MutationObserver(() => {
        document.body.dataset.bellSignals = Number(document.body.dataset.bellSignals || 0) + 1
      }).observe(signal.parentElement, { childList: true })
    JS
  end

  def count_bell_reloads
    execute_script(<<~JS)
      document.addEventListener("turbo:before-fetch-request", (event) => {
        if (event.target.id !== "notification-bell") return
        document.body.dataset.bellReloads = Number(document.body.dataset.bellReloads || 0) + 1
      })
    JS
  end

  # Holds the next bell response on the server after its count is read, so the
  # page gets a stale count only once the test releases it.
  def holding_first_bell_load
    assert_selector "turbo-frame#notification-bell[complete]", visible: :all
    held = Queue.new
    release = Queue.new
    first = true
    hold = ActiveSupport::Notifications.subscribe("process_action.action_controller") do |*, payload|
      next unless first && payload[:controller] == "NotificationsController" && payload[:action] == "bell"

      first = false
      held << :in
      release.pop(timeout: 30)
    end

    wait_until_held = -> { assert held.pop(timeout: Capybara.default_max_wait_time), "the bell's first load never reached the server" }
    yield wait_until_held, -> { release << :go }
  ensure
    release&.push(:go)
    ActiveSupport::Notifications.unsubscribe(hold) if hold
  end

  # Makes the first bell fetch of each page fail when the page calls
  # window.failBellLoad() (:fail), or never answer (:stall).
  def with_first_bell_fetch(outcome)
    script = page.driver.browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)
      (() => {
        const realFetch = window.fetch.bind(window)
        let first = true
        window.fetch = (input, init) => {
          if (first && String(input.url || input).includes(#{bell_notifications_path.to_json})) {
            first = false
            return new Promise((_, reject) => {
              if (#{(outcome == :fail).to_json}) window.failBellLoad = () => reject(new TypeError("Failed to fetch"))
            })
          }
          return realFetch(input, init)
        }
      })()
    JS
    yield
  ensure
    page.driver.browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: script["identifier"]) if script
  end
end
