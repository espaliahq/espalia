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

  should "show a provider's refusal of a membership change as a parameter error" do
    error = assert_raises(Operations::Base::ParameterError) do
      refusals { raise OrgGraph::ProviderRefused, "hibob supplies this unit; change its members there" }
    end
    assert_equal "hibob supplies this unit; change its members there", error.message
  end

  should "show a unit that went missing or retired as a parameter error" do
    error = assert_raises(Operations::Base::ParameterError) do
      refusals { raise OrgGraph::StructureAggregate::UnitUnavailable.new("Unit is retired", retired_name: "Payments") }
    end
    assert_equal "Unit is retired", error.message
  end

  should "show an aggregate's plain ArgumentError as a parameter error" do
    error = assert_raises(Operations::Base::ParameterError) { refusals { raise ArgumentError, "A unit can't succeed itself" } }
    assert_equal "A unit can't succeed itself", error.message
  end

  should "let a RuntimeError subclass through, so its message is never shown as a refusal" do
    assert_raises(FrozenError) { refusals { raise FrozenError, "can't modify frozen Hash: {secret: 1}" } }
  end

  should "let an ArgumentError subclass through, so its message is never shown as a refusal" do
    assert_raises(UncaughtThrowError) { refusals { throw :secret } }
  end

  should "let a missing structure lock through as the bug it is" do
    assert_raises(OrgGraph::Authorization::LockNotHeld) { refusals { raise OrgGraph::Authorization::LockNotHeld, "no lock" } }
  end

  private

  def refusals(&) = @support.send(:refusals, &)
end
