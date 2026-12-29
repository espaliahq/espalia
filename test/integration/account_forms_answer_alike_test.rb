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

    should "send mail only for the address with an account" do
      assert_no_emails { request_reset("nobody@example.com") }
      assert_emails(1) { request_reset("known@example.com") }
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
