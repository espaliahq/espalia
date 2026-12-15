# frozen_string_literal: true

# Capybara 3.40 ends each test's reset with Storage.clearDataForOrigin(origin: "*"),
# and Chrome for Testing 158 refuses "*" as an origin
# ([#844](https://github.com/espaliahq/espalia/issues/844)). When it does, clear
# every cookie, then the storage of the app's origin and of the page the test was
# on. Remove this file once a Capybara release stops sending "*".
module ChromeResetOrigin
  # Notes the page's origin before Capybara's reset leaves it for about:blank.
  # @return [void]
  def reset!
    @origin_before_reset = page_origin if @browser
    super
  end

  private

  def execute_cdp(cmd, params = {})
    super
  rescue Selenium::WebDriver::Error::InvalidArgumentError => e
    raise unless cmd == "Storage.clearDataForOrigin" && params[:origin] == "*" && e.message.include?("is not a valid URL")

    super("Network.clearBrowserCookies")
    [ app_origin, @origin_before_reset ].compact.uniq.each { super(cmd, params.merge(origin: it)) }
  end

  # The page can be on about:blank, behind an alert or in a closed popup, so
  # the app's own origin is cleared whatever the page held.
  def app_origin
    origin_of(Capybara.app_host || Capybara.current_session.server&.base_url)
  end

  def page_origin
    origin_of(current_url)
  rescue Selenium::WebDriver::Error::WebDriverError
    nil
  end

  def origin_of(url)
    uri = URI(url.to_s)
    uri.origin if uri.is_a?(URI::HTTP)
  rescue URI::InvalidURIError
    nil
  end
end

Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetOrigin)
