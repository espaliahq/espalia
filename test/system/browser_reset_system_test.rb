# frozen_string_literal: true

require "application_system_test_case"

class BrowserResetSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant)
    @user = FactoryBot.create(:user, password: TEST_PASSWORD)
    ActsAsTenant.with_tenant(@tenant) { FactoryBot.create(:tenant_user, tenant: @tenant, user: @user) }
  end

  should "leave no session, cookie or local storage behind for the next test (#844)" do
    sign_in_as(@user)
    page.execute_script("document.cookie = 'reset_probe=1; path=/'; localStorage.setItem('reset_probe', '1')")

    Capybara.reset_sessions!

    visit new_user_session_path
    assert_text "Sign in to your account"
    refute_includes page.evaluate_script("document.cookie"), "reset_probe"
    assert_nil page.evaluate_script("localStorage.getItem('reset_probe')")
  end

  should "clear the app's local storage when the test ends away from the app (#844)" do
    visit new_user_session_path
    page.execute_script("localStorage.setItem('reset_probe', '1')")
    visit "about:blank"

    Capybara.reset_sessions!

    visit new_user_session_path
    assert_nil page.evaluate_script("localStorage.getItem('reset_probe')")
  end

  should "clear cookies and the app's local storage when Chrome refuses the \"*\" origin, on any Chrome (#852)" do
    visit new_user_session_path
    page.execute_script("document.cookie = 'reset_probe=1; path=/'; localStorage.setItem('reset_probe', '1')")
    page.driver.browser.execute_cdp("Network.setCookie", name: "elsewhere_probe", value: "1", domain: "elsewhere.test", path: "/")
    assert_equal %w[elsewhere_probe reset_probe], probe_cookies
    visit "about:blank"

    refusing_wildcard_origin { Capybara.reset_sessions! }

    visit new_user_session_path
    assert_empty probe_cookies
    assert_nil page.evaluate_script("localStorage.getItem('reset_probe')")
  end

  should "clear the local storage of the page a test ends on when Chrome refuses the \"*\" origin (#852)" do
    other_origin = Capybara.current_session.server.base_url.sub("127.0.0.1", "localhost")
    visit "#{other_origin}#{new_user_session_path}"
    page.execute_script("localStorage.setItem('reset_probe', '1')")

    refusing_wildcard_origin { Capybara.reset_sessions! }

    visit "#{other_origin}#{new_user_session_path}"
    assert_nil page.evaluate_script("localStorage.getItem('reset_probe')")
  end

  should "not let a response that lands after the reset hand the next test this session (#212)" do
    sign_in_as(@user)
    held = Queue.new
    release = Queue.new
    hold = ActiveSupport::Notifications.subscribe("start_processing.action_controller") do |*, payload|
      next unless payload[:headers]["X-Held"]

      held << :in
      release.pop
    end
    page.execute_script("fetch(arguments[0], { headers: { 'X-Held': '1' } })", assessments_path)
    assert held.pop(timeout: Capybara.default_max_wait_time), "the held request never reached the server"

    reset = page.driver.method(:reset!)
    page.driver.stub(:reset!, -> { reset.call.tap { release << :go } }) { Capybara.reset_sessions! }
    visit "/robots.txt"

    assert_empty page.driver.browser.manage.all_cookies
  ensure
    release&.push(:go)
    ActiveSupport::Notifications.unsubscribe(hold) if hold
  end

  private

  # Answers Capybara's Storage.clearDataForOrigin(origin: "*") with the refusal
  # Chrome 158 sends, word for word, so the fallback in
  # test/support/system/chrome_reset_origin.rb runs on any Chrome.
  def refusing_wildcard_origin(&)
    browser = page.driver.browser
    cdp = browser.method(:execute_cdp)
    refusals = 0
    refuse = lambda do |cmd, **params|
      if cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"
        refusals += 1
        raise Selenium::WebDriver::Error::InvalidArgumentError, "invalid argument: * is not a valid URL"
      end
      cdp.call(cmd, **params)
    end

    browser.stub(:execute_cdp, refuse, &)

    assert_operator refusals, :>=, 1, "Capybara no longer sends origin \"*\": remove chrome_reset_origin.rb and these tests"
  end

  def probe_cookies
    page.driver.browser.execute_cdp("Storage.getCookies")["cookies"].pluck("name").grep(/_probe\z/).sort
  end
end
