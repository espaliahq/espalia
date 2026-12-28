# frozen_string_literal: true

require "test_helper"

# Guards #469: a business date is the tenant's today, read through
# Tenant#today, and never the server's UTC date. A tenant ten hours ahead of
# UTC lives in tomorrow for ten hours of every day.
class TenantTodayGuardTest < ActiveSupport::TestCase
  BARE_TODAY = /
    \bDate\.(?:current|today|yesterday|tomorrow)\b |
    \bTime\.zone\.today\b |
    \bDateTime\.now\b |
    \bTime\.(?:now|current)(?:\.utc)?\.to_date\b
  /x

  test "no business date reads the server's clock outside Tenant#today" do
    offenders = files_reading_the_clock

    assert_empty offenders, <<~MSG
      These files read today's date without the tenant's time zone:
        #{offenders.join("\n  ")}
      Use tenant.today (Tenant#today) instead, so a tenant ahead of or behind UTC gets its own day.
    MSG
  end

  private

  def files_reading_the_clock
    Dir[Rails.root.join("app/**/*.rb")].filter_map do |path|
      relative = Pathname(path).relative_path_from(Rails.root).to_s
      relative if File.read(path).match?(BARE_TODAY)
    end
  end
end
