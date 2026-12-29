# frozen_string_literal: true

require "test_helper"

# Posts each form that looks an account up by a typed address, once for an
# address with an account and once for one without, and compares the answers.
class AccountFormsAnswerAlikeTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup { @known = create(:user, email: "known@example.com", password: "right-password-1", password_confirmation: "right-password-1") }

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

    should "queue a reset only for the address with an account" do
      assert_no_enqueued_jobs(only: Users::ResetPasswordInstructionsJob) { request_reset("nobody@example.com") }
      assert_enqueued_with(job: Users::ResetPasswordInstructionsJob, args: [ @known, @known.credentials_stamp ]) do
        request_reset("known@example.com")
      end
    end

    should "send nothing when the credentials are replaced before the job runs" do
      request_reset("known@example.com")
      @known.reload.replace_credentials!

      assert_no_emails { perform_enqueued_jobs }
      assert_nil @known.reload.reset_password_token
    end

    should "queue a stamp keyed by the app's secret, not a plain digest of the credentials" do
      plain = OpenSSL::Digest::SHA256.hexdigest("#{@known.email}\0#{@known.encrypted_password}")

      assert_not_equal plain, @known.credentials_stamp
      assert_not_includes @known.credentials_stamp, @known.encrypted_password
    end

    should "send nothing when the password changes before the job runs" do
      request_reset("known@example.com")
      @known.reload.update!(password: "another-password-2", password_confirmation: "another-password-2")

      assert_no_emails { perform_enqueued_jobs }
    end

    should "make the token in the job, so none is queued, and mail a link that carries it" do
      request_reset("known@example.com")

      assert_nil @known.reload.reset_password_token
      assert_equal [ Users::ResetPasswordInstructionsJob ], enqueued_jobs.map { it[:job] }

      perform_enqueued_jobs
      token = ActionMailer::Base.deliveries.last.body.encoded[/reset_password_token=([^"&\s]+)/, 1]

      assert token, "the mail carries no token"
      assert_equal @known.reload.reset_password_token, Devise.token_generator.digest(User, :reset_password_token, token)
    end

    should "report a reset the queue refused, and answer as for any address" do
      reported = []
      refuse = ->(*) { raise ActiveJob::EnqueueError, "refused" }
      known = Rails.error.stub(:report, ->(error, **) { reported << error }) do
        ActiveJob::Base.queue_adapter.stub(:enqueue, refuse) { request_reset("known@example.com") }
      end

      assert_equal [ ActiveJob::EnqueueError ], reported.map(&:class)
      assert_equal request_reset("nobody@example.com"), known
    end

    [ ActiveJob::EnqueueError, ActiveRecord::ConnectionNotEstablished ].each do |error|
      should "answer as for any address when queueing the reset raises #{error.name}" do
        known = Users::ResetPasswordInstructionsJob.stub(:perform_later, ->(*) { raise error }) do
          request_reset("known@example.com")
        end

        assert_equal request_reset("nobody@example.com"), known
      end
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
