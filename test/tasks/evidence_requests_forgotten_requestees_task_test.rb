# frozen_string_literal: true

require "test_helper"
require "rake"

# The backfill for requests to people forgotten before the erase closed them
# ([#764](https://github.com/espaliahq/espalia/issues/764)).
class EvidenceRequestsForgottenRequesteesTaskTest < ActiveSupport::TestCase
  TASKS = %w[evidence:requests:forgotten_requestees:dry_run evidence:requests:forgotten_requestees:close].freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @assessee = create(:person, tenant: @tenant)
      @asked = create(:person, tenant: @tenant)
      @handler = PersonDevelopment::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      @handler.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @request_id = ask(@asked)
    end
    @names = [ @asked.name, @assessee.name ]
    forget_without_the_erase(@asked)
  end

  teardown { TASKS.each { Rake::Task[it].reenable } }

  should "count in a dry run and change nothing" do
    output = run_task("dry_run")

    assert_includes output, "[#{@tenant.id}] would close 1"
    assert_equal "pending", status
    assert_equal 0, closes.size
  end

  should "close once, on the request's stream, keep what was asked, and change nothing on a second run" do
    first = run_task("close")
    second = run_task("close")

    assert_includes first, "[#{@tenant.id}] closed 1"
    assert_includes second, "[#{@tenant.id}] closed 0"
    assert_equal "closed", status
    assert_equal "How did the launch go?", ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(@request_id).message }
    assert_equal 1, closes.size
    assert_equal "system", closes.first.metadata[:acting_via].to_s
  end

  should "leave requests to people still here, and requests about someone forgotten" do
    kept = ActsAsTenant.with_tenant(@tenant) { ask(create(:person, tenant: @tenant)) }
    forget_without_the_erase(@assessee)

    assert_includes run_task("dry_run"), "[#{@tenant.id}] would close 0"
    assert_includes run_task("close"), "[#{@tenant.id}] closed 0"
    assert_equal "pending", ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(kept).status }
  end

  should "print no name or message" do
    output = run_task("dry_run") + run_task("close")

    [ *@names, "How did the launch go?" ].each { assert_not_includes output, it }
  end

  private

  # As people were forgotten before the erase closed their requests.
  def forget_without_the_erase(person)
    person.update_columns(forgotten_at: Time.current, name: "Former member")
  end

  def ask(person)
    SecureRandom.uuid_v7.tap do |request_id|
      @handler.request_evidence(@assessee.id, @framework_id, request_id, requested_by_id: @assessee.id,
        requestee_person_id: person.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3,
        message: "How did the launch go?")
    end
  end

  def run_task(name)
    capture_io { Rake::Task["evidence:requests:forgotten_requestees:#{name}"].invoke }.first
  ensure
    Rake::Task["evidence:requests:forgotten_requestees:#{name}"].reenable
  end

  def status = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(@request_id).status }

  def closes
    stream = ActsAsTenant.with_tenant(@tenant) { EventStreamNaming.person_development_stream(@assessee.id, @framework_id) }
    Rails.configuration.event_store.read.stream(stream).to_a.select do |event|
      event.class.name.demodulize == "EvidenceRequestClosed" && event.data[:request_id] == @request_id
    end
  end
end
