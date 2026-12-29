# frozen_string_literal: true

# Makes and mails a password reset for an account whose address someone typed.
# The request only queues this job, so a reset for an address with an account
# does no more in the request than one for an address without, and the raw
# token lives only in this process and the mail, never in the queue.
class Users::ResetPasswordInstructionsJob < ApplicationJob
  queue_as :default
  discard_on ActiveJob::DeserializationError

  # @param user [User]
  # @return [void]
  def perform(user)
    user.send_reset_password_instructions
  end
end
