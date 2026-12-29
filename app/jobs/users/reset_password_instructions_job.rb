# frozen_string_literal: true

# Makes and mails a password reset for an account whose address someone typed.
# The request only queues this job, so it makes no token and sends no mail, and
# the raw token lives only in this process and the mail, never in the queue.
class Users::ResetPasswordInstructionsJob < ApplicationJob
  queue_as :default
  discard_on ActiveJob::DeserializationError

  # @param user [User]
  # @param stamp [String] the account's {User#credentials_stamp} at the request
  # @return [void]
  def perform(user, stamp)
    user.send_requested_reset_password_instructions(stamp)
  end
end
