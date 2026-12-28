# frozen_string_literal: true

require "test_helper"

class Views::Evidence::ConversationChromeTest < ActiveSupport::TestCase
  def short_date(time, zone:)
    ActsAsTenant.with_tenant(create(:tenant, time_zone: zone)) do
      Object.new.extend(Views::Evidence::ConversationChrome).short_date(time)
    end
  end

  should "say Today, or name the day, on the tenant's calendar, ahead of UTC and behind it" do
    travel_to Time.utc(2026, 12, 11, 15, 30) do
      assert_equal "Today", short_date(Time.utc(2026, 12, 11, 15, 5), zone: "Asia/Tokyo")
      assert_equal "11 Dec", short_date(Time.utc(2026, 12, 11, 14, 55), zone: "Asia/Tokyo")
      assert_equal "Today", short_date(Time.utc(2026, 12, 11, 8, 5), zone: "America/Los_Angeles")
      assert_equal "10 Dec", short_date(Time.utc(2026, 12, 11, 7, 55), zone: "America/Los_Angeles")
      assert_equal "31 Dec 2025", short_date(Time.utc(2026, 1, 1, 5), zone: "America/Los_Angeles")
    end
  end
end
