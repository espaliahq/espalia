# frozen_string_literal: true

require "test_helper"

class Views::Tenant::OrgGraph::Settings::SourceChoiceTest < ActiveSupport::TestCase
  CHOICE = Views::Tenant::OrgGraph::Settings::SourceChoice
  CONNECTED = { connected: true }.freeze
  DISCONNECTED = { connected: false }.freeze

  def level(provider, live_units) = { provider:, live_units: }

  should "offer a field picker only for an empty type while the HRIS is connected" do
    assert CHOICE.field_picker?(CONNECTED, level("espalia", 0))
    assert_not CHOICE.field_picker?(CONNECTED, level("espalia", 2))
    assert_not CHOICE.field_picker?(DISCONNECTED, level("hibob", 0))
  end

  should "offer to hold an empty type in Espalia only when an HRIS supplies it" do
    assert CHOICE.hand_back?(level("hibob", 0))
    assert_not CHOICE.hand_back?(level("espalia", 0))
    assert_not CHOICE.hand_back?(level("hibob", 2))
  end

  should "send a type that holds units to the handover when it could move either way" do
    assert CHOICE.handover?(CONNECTED, level("espalia", 2))
    assert CHOICE.handover?(DISCONNECTED, level("hibob", 2))
    assert_not CHOICE.handover?(DISCONNECTED, level("espalia", 2))
    assert_not CHOICE.handover?(CONNECTED, level("hibob", 0))
  end

  should "leave an admin no choice only for an Espalia type while no HRIS is connected" do
    assert_not CHOICE.any?(DISCONNECTED, level("espalia", 0))
    assert_not CHOICE.any?(DISCONNECTED, level("espalia", 2))
    [ level("espalia", 0), level("espalia", 2), level("hibob", 0), level("hibob", 2) ].each do
      assert CHOICE.any?(CONNECTED, it)
    end
    assert CHOICE.any?(DISCONNECTED, level("hibob", 0))
    assert CHOICE.any?(DISCONNECTED, level("hibob", 2))
  end
end
