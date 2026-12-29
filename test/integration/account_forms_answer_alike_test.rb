# frozen_string_literal: true

require "test_helper"

# Posts each form that looks an account up by a typed address, once for an
# address with an account and once for one without, and compares the answers.
class AccountFormsAnswerAlikeTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup { create(:user, email: "known@example.com", password: "right-password-1", password_confirmation: "right-password-1") }

  context "a password reset request" do
    should "answer an address with an account and one without in the same way" do
      known = request_reset("known@example.com")
      unknown = request_reset("nobody@example.com")

      assert_equal known, unknown
      assert_equal 303, known[:status]
      assert_equal new_user_session_url, known[:location]
      assert_match(/If your email address exists/, known[:notice])
    end

    should "answer a blank or malformed address in the same way too" do
      known = request_reset("known@example.com")

      assert_equal known, request_reset("")
      assert_equal known, request_reset("not an address")
    end

    should "queue mail only for the address with an account" do
      assert_no_enqueued_emails { request_reset("nobody@example.com") }
      assert_enqueued_email_with Devise::Mailer, :reset_password_instructions, args: ->(args) { args.first == User.find_by(email: "known@example.com") } do
        request_reset("known@example.com")
      end
    end

    should "queue mail whose link carries the token the account holds" do
      request_reset("known@example.com")
      perform_enqueued_jobs

      token = ActionMailer::Base.deliveries.last.body.encoded[/reset_password_token=([^"&\s]+)/, 1]

      assert token, "the mail carries no token"
      assert_equal User.find_by(email: "known@example.com").reset_password_token,
        Devise.token_generator.digest(User, :reset_password_token, token)
    end

    should "hold the mail until the transaction it was asked for in commits" do
      User.transaction do
        User.send_reset_password_instructions(email: "known@example.com")

        assert_no_enqueued_emails
      end

      assert_enqueued_emails 1
    end
  end

  context "a sign-in" do
    should "give one message for a wrong password and for an unknown address" do
      wrong_password = sign_in_as("known@example.com", "wrong-password-1")
      unknown = sign_in_as("nobody@example.com", "wrong-password-1")

      assert_equal wrong_password, unknown
      assert_match(/Invalid email or password/i, wrong_password[:alert])
    end
  end

  private

  def request_reset(email)
    post user_password_path, params: { user: { email: } }
    { status: response.status, location: response.location, notice: flash[:notice], alert: flash[:alert] }
  end

  def sign_in_as(email, password)
    post user_session_path, params: { user: { email:, password: } }
    { status: response.status, location: response.location, alert: flash[:alert], body: response.body[/Invalid[^<]*/i] }
  end
end
