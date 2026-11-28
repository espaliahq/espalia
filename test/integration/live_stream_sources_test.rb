# frozen_string_literal: true

require "test_helper"

# Turbo's own stream helper subscribes through Turbo::StreamsChannel, which
# accepts any name it signed and checks no rights. Every page must subscribe
# through a Live channel instead.
class LiveStreamSourcesTest < ActiveSupport::TestCase
  HELPER = "app/components/helpers/live_stream_helpers.rb"
  TURBO_SUBSCRIPTION = /turbo_stream_from|turbo[-_]cable[-_]stream[-_]source/

  should "subscribe to no stream outside the Live helper" do
    offenders = Rails.root.glob("app/**/*.{rb,erb,js}").filter_map do |path|
      relative = path.relative_path_from(Rails.root).to_s
      relative if relative != HELPER && path.read.match?(TURBO_SUBSCRIPTION)
    end

    assert_empty offenders, "subscribe with live_stream_from and a Live channel"
  end

  should "leave Turbo's helper out of every component" do
    assert_not Components::Base.include?(Phlex::Rails::Helpers::TurboStreamFrom)
  end
end
