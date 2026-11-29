# frozen_string_literal: true

# A live-update stream that re-checks its subscriber before every message.
#
# Turbo's own channel delivers to anyone holding a name it signed, for as long
# as the socket stays open. Each subclass instead names who may listen
# ({#entitled?}), and the check runs at subscribe and again before each
# transmit, so a right lost mid-session stops the stream at the next message.
#
# Names are signed with this app's own verifier rather than Turbo's, so
# `Turbo::StreamsChannel` cannot verify them and no stock subscription reaches
# these streams.
class Live::Channel < ActionCable::Channel::Base
  # Raised when a broadcast has no value for one of its name's parts. Such a
  # name matches no subscriber, so the update would vanish without a trace.
  class UnnamedStream < ArgumentError; end

  class << self
    # @param parts [Array<#to_gid_param, #to_s>] the values that pick out one stream
    # @return [String] the signed name a page hands to its subscription
    def signed_name(*parts) = verifier.generate([ kind, *named(parts) ])

    # Replaces `target` with `html` for every entitled subscriber of the stream.
    #
    # @param parts [Array] as for {.signed_name}
    # @param target [String] DOM id to replace
    # @param html [String]
    # @return [void]
    def broadcast_replace(*parts, target:, html:)
      return unless nameable?(*parts)

      Turbo::StreamsChannel.broadcast_replace_to(stream_name(named(parts)), target:, html:)
    end

    # Whether every part has a value. A broadcast without one is a bug, so this
    # raises in development and test, and logs in production.
    #
    # @param parts [Array]
    # @raise [UnnamedStream] in development and test when a part is blank
    # @return [Boolean]
    def nameable?(*parts)
      named(parts)
      true
    rescue UnnamedStream
      raise if Rails.env.local?

      Rails.logger.error("[#{name}] Broadcast dropped: its stream has no name")
      false
    end

    # @param parts [Array<String>]
    # @return [String] the pub/sub key subscribers stream from
    def stream_name(parts) = [ "live", kind, *parts ].join(":")

    # @return [String] e.g. "framework_activity" for Live::FrameworkActivityChannel
    def kind = name.demodulize.delete_suffix("Channel").underscore

    # @return [ActiveSupport::MessageVerifier]
    def verifier = Rails.application.message_verifier("live_streams")

    private

    def named(parts)
      parts.map { |part| part.respond_to?(:to_gid_param) ? part.to_gid_param : part.to_s }.tap do |names|
        raise UnnamedStream, "#{name} needs #{parts.size} parts, got a blank one" if names.any?(&:blank?)
      end
    end
  end

  # @return [void]
  def subscribed
    @parts = verified_parts
    return reject unless @parts && listening_allowed?

    stream_from self.class.stream_name(@parts), method(:relay), coder: ActiveSupport::JSON
  end

  private

  def relay(message)
    if listening_allowed?
      transmit message, via: "streamed from #{self.class.kind}"
    else
      stop_all_streams
    end
  rescue => e
    stop_all_streams
    Rails.logger.warn("[#{self.class.name}] Relay failed: #{e.class}")
  end

  # A check that raises answers no: a refusal at subscribe, a stopped stream after.
  # The account is read afresh each time, as the connection's copy keeps a
  # cleared global-admin flag, and outlives a deleted account.
  def listening_allowed?
    @listener = User.find_by(id: current_user.id)
    listener.present? && entitled?
  rescue => e
    Rails.logger.warn("[#{self.class.name}] Rights check failed: #{e.class}")
    false
  end

  # @return [User, nil] the subscribing account as stored now
  attr_reader :listener

  # @return [Boolean] whether {#listener} may receive this stream now
  def entitled? = raise(NotImplementedError)

  # @return [Integer] how many parts a name of this stream carries
  def part_count = raise(NotImplementedError)

  def verified_parts
    signed = params[:signed_stream_name]
    kind, *parts = self.class.verifier.verified(signed) if signed.is_a?(String)
    parts if kind == self.class.kind && parts.size == part_count
  end
end
