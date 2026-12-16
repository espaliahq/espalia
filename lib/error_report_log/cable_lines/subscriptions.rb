# frozen_string_literal: true

# Prepended on ActionCable::Connection::Subscriptions. A command's line names its kind and the channel
# the server found for it, never the command's identifier or data. The error's message can quote them,
# so it is capped.
module ErrorReportLog::CableLines::Subscriptions
  # @param data [Hash] the decoded command
  # @return [void]
  def execute_command(data)
    case data["command"]
    when "subscribe"   then add data
    when "unsubscribe" then remove data
    when "message"     then perform_action data
    else
      logger.error "Received unrecognized command#{ErrorReportLog::CableLines.from(connection)}"
    end
  rescue Exception => e
    @connection.rescue_with_handler(e)
    logger.error "Could not execute #{command_kind(data)}#{channel_of(data)}#{ErrorReportLog::CableLines.from(connection)} " \
                 "[#{ErrorReportLog.capped(ErrorReportLog.describe(e))}]: #{ErrorReportLog::CableLines.frames(e, count: 5, separator: " | ")}"
  end

  # @param data [Hash]
  # @return [void]
  def add(data)
    id_key = data["identifier"]
    id_options = ActiveSupport::JSON.decode(id_key).with_indifferent_access

    return if subscriptions.key?(id_key)

    subscription_klass = id_options[:channel].safe_constantize

    if subscription_klass && ActionCable::Channel::Base > subscription_klass
      subscription = subscription_klass.new(connection, id_key, id_options)
      subscriptions[id_key] = subscription
      subscription.subscribe_to_channel
    else
      logger.error "Subscription class not found#{ErrorReportLog::CableLines.from(connection)}"
    end
  end

  # @param data [Hash]
  # @return [void]
  def remove(data)
    subscription = subscription_for(data)
    logger.info "Unsubscribing from channel#{": #{subscription.class.name}" if subscription}#{ErrorReportLog::CableLines.from(connection)}"
    remove_subscription find(data)
  end

  private

  def command_kind(data)
    kind = data["command"] if data.is_a?(Hash)
    ErrorReportLog::CableLines::COMMANDS.include?(kind) ? "#{kind} command" : "command"
  end

  def channel_of(data)
    subscription = subscription_for(data)
    subscription ? " on #{subscription.class.name}" : ""
  end

  def subscription_for(data) = (subscriptions[data["identifier"]] if data.is_a?(Hash))
end
