# frozen_string_literal: true

require "test_helper"

class Operations::Integrations::HrisLevelHandoverSupportTest < ActiveSupport::TestCase
  setup do
    @support = Class.new { include Operations::Integrations::HrisLevelHandoverSupport }.new
  end

  should "show an aggregate's plain RuntimeError as a parameter error" do
    error = assert_raises(Operations::Base::ParameterError) { refusals { raise "That person has already left" } }
    assert_equal "That person has already left", error.message
  end

  should "let a RuntimeError subclass through, so its message is never shown as a refusal" do
    assert_raises(FrozenError) { refusals { raise FrozenError, "can't modify frozen Hash: {secret: 1}" } }
  end

  should "let a missing structure lock through as the bug it is" do
    assert_raises(OrgGraph::Authorization::LockNotHeld) { refusals { raise OrgGraph::Authorization::LockNotHeld, "no lock" } }
  end

  private

  def refusals(&) = @support.send(:refusals, &)
end
