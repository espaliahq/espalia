# frozen_string_literal: true

# Prepended on ActionCable::Channel::Base. An action the channel refuses is named only when the
# channel defines a method by that name, and its data never.
module ErrorReportLog::CableLines::Channel
  # @param data [Hash] the decoded message
  # @return [void]
  def perform_action(data)
    action = extract_action(data)

    if processable_action?(action)
      payload = { channel_class: self.class.name, action: action, data: data }
      ActiveSupport::Notifications.instrument("perform_action.action_cable", payload) do
        dispatch_action(action, data)
      end
    else
      named = self.class.method_defined?(action) || self.class.private_method_defined?(action)
      logger.error "Unable to process #{self.class.name}#{named ? "##{action}" : ' action'}" \
                   "#{ErrorReportLog::CableLines.from(connection)}"
    end
  end
end
