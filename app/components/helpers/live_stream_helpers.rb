# frozen_string_literal: true

# Subscribes the page to one {Live::Channel} stream. Turbo's own
# `turbo_stream_from` is deliberately not available: it signs for
# `Turbo::StreamsChannel`, which checks nobody.
module Components::Helpers::LiveStreamHelpers
  # @param channel [Class<Live::Channel>]
  # @param parts [Array] the values naming the stream, as the broadcast names them
  # @return [void]
  def live_stream_from(channel, *parts)
    tag(:turbo_cable_stream_source, channel: channel.name, signed_stream_name: channel.signed_name(*parts))
  end
end
