# frozen_string_literal: true

require "test_helper"

class WithRoutingKeepsDeviseTest < ActionDispatch::IntegrationTest
  should "leave the app's sign-in controllers in place after a block that draws devise_for" do
    with_routing do |set|
      set.draw { devise_for :users }

      assert_equal "devise/omniauth_callbacks", Devise.mappings[:user].controllers[:omniauth_callbacks]
    end

    assert_equal "users/omniauth_callbacks", Devise.mappings[:user].controllers[:omniauth_callbacks]
    assert_equal "users/sessions", Devise.mappings[:user].controllers[:sessions]
  end

  should "send a failed Google sign-in to the sign-in page after such a block" do
    with_routing { |set| set.draw { devise_for :users } }
    OmniAuth.config.mock_auth[:google_oauth2] = :invalid_credentials

    get user_google_oauth2_omniauth_callback_path

    assert_redirected_to new_user_session_path
  end
end
