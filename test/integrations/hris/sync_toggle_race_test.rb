# frozen_string_literal: true

require "test_helper"

# A sync and a settings save at once, so each must see the other's committed rows.
class Hris::SyncToggleRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  class Adapter < Hris::BaseAdapter
    def provider_name = "hibob"
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      3.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
    end
    @began = Tenant.find(@tenant.id)
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "record no hold, and send no notice, once the sync is turned off while a run records one" do
    outcomes = race(first: -> { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false }) },
                    second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert_nothing_held
  end

  should "record no hold once another account is saved while a run records one" do
    outcomes = race(first: -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") },
                    second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert_nothing_held
  end

  should "record no hold once the HRIS is disconnected while a run records one" do
    outcomes = race(first: -> { Tenant.find(@tenant.id).disconnect_hris! },
                    second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert_nothing_held
  end

  should "record no leaving date once the HRIS is disconnected or another account saved while a run records one" do
    person_id = ActsAsTenant.with_tenant(@tenant) { Person.first.id }
    record = lambda do
      HrisSyncIssue.record_leaving_date_held(person_id:, provider: "hibob", hris_left_on: Date.current - 30,
                                             held_left_on: Date.current, syncing_as: @began)
    end
    saves = [ -> { Tenant.find(@tenant.id).disconnect_hris! },
              -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") } ]

    saves.each do |save|
      @tenant.update_columns(hris_config: @began.hris_config, hris_credentials: @began.hris_credentials)
      assert_equal %i[committed committed], race(first: save, second: record)
      ActsAsTenant.with_tenant(@tenant) { assert_not HrisSyncIssue.exists?(kind: "leaving_date_held") }
    end
  end

  should "clear no leaving date another account recorded once it is saved while a run clears" do
    person_id = ActsAsTenant.with_tenant(@tenant) { Person.first.id }
    save_and_record = lambda do
      Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
      HrisSyncIssue.record_leaving_date_held(person_id:, provider: "hibob", hris_left_on: Date.current - 30, held_left_on: Date.current)
    end

    outcomes = race(first: save_and_record, second: -> { HrisSyncIssue.clear_leaving_date_held(person_id, syncing_as: @began) })

    assert_equal %i[committed committed], outcomes
    ActsAsTenant.with_tenant(@tenant) { assert HrisSyncIssue.exists?(kind: "leaving_date_held", person_id:) }
  end

  should "record no hold, and send no notice, once the sync is turned off and on again for the same account while a run records one" do
    off_and_on = lambda do
      Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false })
      Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: true })
    end

    outcomes = race(first: off_and_on, second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert Tenant.find(@tenant.id).hris_syncs_as?(Tenant.find(@tenant.id)), "the sync is on again for the same account"
    assert_nothing_held
  end

  should "record no hold for a run that began before the sync was turned off and on again" do
    adapter = Adapter.new(Tenant.find(@tenant.id))
    Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false })
    Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: true })
    adapter.send(:tenant).reload
    ActsAsTenant.with_tenant(@tenant) { adapter.send(:record_empty_response) }

    assert_nothing_held
  end

  should "record the hold for a run whose account still stands" do
    ActsAsTenant.with_tenant(@tenant) { Adapter.new(@began).send(:record_empty_response) }

    ActsAsTenant.with_tenant(@tenant) { assert HrisSyncIssue.exists?(kind: "leavings_held") }
  end

  should "let a run that holds the hold finish before a settings save clears it" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 3, missing: 3, inactive: 0, employed: 3, returned_nobody: true)
    end
    HrisLeavingsConfirmation.singleton_class.prepend(PauseOnVoid)

    outcomes = race_midway(first: -> { Adapter.new(@began).send(:record_empty_response) },
                           second: -> { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false }) },
                           at: :hold_locked)

    assert_equal %i[committed committed], outcomes
    ActsAsTenant.with_tenant(@tenant) { assert_not HrisSyncIssue.exists?(kind: "leavings_held") }
  end

  should "record no hold for an account saved before the passes reload the tenant" do
    adapter = Adapter.new(Tenant.find(@tenant.id))
    Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
    adapter.send(:tenant).reload
    ActsAsTenant.with_tenant(@tenant) { adapter.send(:record_empty_response) }

    assert_nothing_held
  end

  should "keep a hold, and its confirmation, another run records while a run that saw none clears" do
    confirmation = confirm_a_hold_while_clearing(as_seen: [])

    ActsAsTenant.with_tenant(@tenant) { assert HrisSyncIssue.exists?(kind: "leavings_held") }
    assert_equal "pending", confirmation.reload.outcome
  end

  context "the Org Graph" do
    setup { @tenant.claim_hris_facts! }

    should "write no fact once another account is saved while a run writes one" do
      outcomes = race(first: -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") },
                      second: -> { record_differences })

      assert_equal %i[committed committed], outcomes
      assert_empty people_written
    end

    should "write no fact once the HRIS is disconnected while a run writes one" do
      outcomes = race(first: -> { Tenant.find(@tenant.id).disconnect_hris! },
                      second: -> { record_differences })

      assert_equal %i[committed committed], outcomes
      assert_empty people_written
    end

    should "write no fact for anyone after another account is saved between two people" do
      result = record_differences(between: -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") })

      assert_equal [ staff.first.id ], people_written
      assert_equal 2, result[:org_graph_skipped_after_account_change]
    end

    should "write no fact for anyone after the HRIS is disconnected between two people" do
      result = record_differences(between: -> { Tenant.find(@tenant.id).disconnect_hris! })

      assert_equal [ staff.first.id ], people_written
      assert_equal 2, result[:org_graph_skipped_after_account_change]
    end

    should "go on writing for the same account when the sync is switched off between two people" do
      result = record_differences(between: -> { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false }) })

      assert_equal staff.map(&:id).sort, people_written.sort
      assert_equal 0, result[:org_graph_skipped_after_account_change]
    end
  end

  should "keep a hold another run records while a clear for every hold runs" do
    confirm_a_hold_while_clearing(as_seen: nil)

    ActsAsTenant.with_tenant(@tenant) { assert HrisSyncIssue.exists?(kind: "leavings_held") }
  end

  # Stops the run once it holds the hold, where a save that took the tenant
  # first would wait for it while it waits for the tenant.
  module PauseOnVoid
    def void_pending!(...)
      TwoConnectionRace::Midway.reached!(:hold_locked)
      super
    end
  end

  # Stops a clear once it has read the hold, before it decides what to settle.
  module PauseOnLoad
    def load(...)
      super.tap { TwoConnectionRace::Midway.reached!(:hold_read) }
    end
  end

  private

  # Pauses a clear once it has read the hold, records and confirms a hold on
  # this connection, then lets the clear finish.
  def confirm_a_hold_while_clearing(as_seen:)
    HrisSyncIssue.const_get(:ActiveRecord_Relation).prepend(PauseOnLoad)
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    clearing = in_thread do
      Thread.current.thread_variable_set(:midway, [ :hold_read, reached, resume ])
      HrisSyncIssue.clear_leavings_held(as_seen:)
    end
    reached.pop(timeout: 15) or flunk("the clear never read the hold: #{clearing.join(1)&.value.inspect}")
    confirmation = ActsAsTenant.with_tenant(@tenant) do
      hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 2, missing: 2, inactive: 0, employed: 3,
                                                people_digest: "d" * 64)
      HrisLeavingsConfirmation.confirm!(hold, user_id: SecureRandom.uuid).first
    end
    resume << true
    assert_equal :committed, clearing.join(15)&.value
    confirmation
  ensure
    resume&.push(true)
    if clearing.nil? || stopped?(clearing)
      @writers_unconfirmed = false
    else
      flunk "a writer could not be confirmed stopped" unless $!
    end
  end

  def staff = ActsAsTenant.with_tenant(@tenant) { Person.order(:external_id).to_a }

  # Pass 2b for every person, as a run that began with @began writes it.
  # +between+ runs once the first person's write has committed.
  def record_differences(between: nil)
    adapter = Hris::Hibob::Adapter.new(@began)
    adapter.singleton_class.prepend(SaveBetweenWrites) if between
    adapter.instance_variable_set(:@between, between)
    result = adapter.send(:build_initial_result)
    rows = staff.to_h { [ it, { title: "Software Engineer", status: "active" } ] }
    ActsAsTenant.with_tenant(@tenant) { adapter.send(:record_org_graph_differences, rows, {}, result) }
    adapter.send(:note_writes_skipped, result)
    assert_empty result[:errors]
    result
  end

  module SaveBetweenWrites
    private

    def writing_as_began(&)
      @between.call if (@writes = @writes.to_i + 1) == 2
      super
    end
  end

  def people_written
    ActsAsTenant.with_tenant(@tenant) do
      staff.map(&:id).select { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(it)).count.positive? }
    end
  end

  def assert_nothing_held
    ActsAsTenant.with_tenant(@tenant) { assert_not HrisSyncIssue.exists?(kind: "leavings_held") }
    assert_not Noticed::Event.where(type: "HrisLeavingsHeldNotifier").exists?([ "params->>'tenant_id' = ?", @tenant.id ])
  end
end
