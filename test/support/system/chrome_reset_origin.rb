# frozen_string_literal: true

# Capybara 3.40 ends each test's reset with Storage.clearDataForOrigin(origin: "*"),
# and Chrome for Testing 158 refuses "*" as an origin (#844). When it does, clear
# every cookie, then the storage of the origin the test was on. Remove this file
# once a Capybara release stops sending "*".
module ChromeResetOrigin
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
    super(cmd, params.merge(origin: @origin_before_reset)) if @origin_before_reset
  end

  def page_origin
    uri = URI(current_url)
    uri.origin if uri.is_a?(URI::HTTP)
  rescue Selenium::WebDriver::Error::WebDriverError, URI::InvalidURIError
    nil
  end
end

Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeResetOrigin)
