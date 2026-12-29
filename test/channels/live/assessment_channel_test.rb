# frozen_string_literal: true

require "test_helper"

class Live::AssessmentChannelTest < ActionCable::Channel::TestCase
  include LiveChannelHelpers
  include LiveTenantChannelFailures

  # The eighth is ForgottenSubjectRefusal's lookup of the assessee, in AssessmentPolicy#show?.
  # The ninth reads the stream of an assessment with no recorded-manager row, which tells
  # "never recorded" from "recorded as having no manager".
  QUERIES_PER_MESSAGE = 9

  setup do
    @tenant = create(:tenant)
    @manager = account_in(@tenant)
    @assessee = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager: person_of(@manager, @tenant)) }
    @assignment = ActsAsTenant.with_tenant(@tenant) do
      create(:person_framework_assignment, tenant: @tenant, person_id: @assessee.id)
    end
    @parts = [ @tenant.id, @assignment.framework_id, @assessee.id ]
  end

  should "stream to the assessee's manager" do
    subscribe_as(@manager, Live::AssessmentChannel.signed_name(*@parts))

    assert subscription.confirmed?
    assert_has_stream Live::AssessmentChannel.stream_name(@parts)
    assert_relayed
  end

  should "refuse a member who may not see the assessment" do
    assert_refuses(account_in(@tenant), Live::AssessmentChannel.signed_name(*@parts))
  end

  should "refuse an admin of another tenant holding a valid name" do
    assert_refuses(account_in(create(:tenant), role: :admin), Live::AssessmentChannel.signed_name(*@parts))
  end

  should "refuse a name it did not sign for this channel" do
    assert_refuses(@manager, *foreign_names(@parts))
  end

  should "stop streaming once the manager changes" do
    subscribe_as(@manager, Live::AssessmentChannel.signed_name(*@parts))
    ActsAsTenant.with_tenant(@tenant) { @assessee.update!(manager: nil) }

    assert_cut_off
  end

  should "stop streaming once a rating delegation is revoked" do
    delegate = account_in(@tenant)
    delegation = ActsAsTenant.with_tenant(@tenant) do
      create(:manager_assessment_delegation, tenant: @tenant, person_id: @assessee.id,
        framework_id: @assignment.framework_id, delegate_person_id: person_of(delegate, @tenant).id)
    end
    subscribe_as(delegate, Live::AssessmentChannel.signed_name(*@parts))

    assert_relayed

    ActsAsTenant.with_tenant(@tenant) { delegation.update!(status: "revoked") }

    assert_cut_off
  end

  should "refuse the manager once the assessee is forgotten" do
    forget(@assessee)

    assert_refuses(@manager, Live::AssessmentChannel.signed_name(*@parts))
  end

  should "stop streaming once the assessee is forgotten" do
    subscribe_as(@manager, Live::AssessmentChannel.signed_name(*@parts))

    assert_relayed

    forget(@assessee)

    assert_cut_off
  end

  should "check the rule with a pinned number of queries per message" do
    subscribe_as(@manager, Live::AssessmentChannel.signed_name(*@parts))

    assert_queries_per_message(QUERIES_PER_MESSAGE)
  end

  should "reach the manager when a projection runs outside any request" do
    subscribe_as(@manager, Live::AssessmentChannel.signed_name(*@parts))
    sent = []

    assert_nil ActsAsTenant.current_tenant
    Turbo::StreamsChannel.stub(:broadcast_replace_to, ->(name, **) { sent << name }) do
      Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id))
    end

    assert_equal [ Live::AssessmentChannel.stream_name(@parts) ], sent
    assert_has_stream sent.first
  end

  should "fail loudly when a broadcast has no tenant" do
    assert_raises(Live::Channel::UnnamedStream) do
      Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: nil))
    end
  end

  context "coalescing (#638)" do
    should "send one signal for a block that broadcasts the same assessment twice" do
      sent = capture_pings do
        Live::AssessmentChannel.coalescing do
          2.times { Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id)) }
        end
      end

      assert_equal 1, sent.size
    end

    should "send nothing for a write whose transaction rolls back, and leave the next write its own signal" do
      sent = capture_pings do
        assert_raises(RuntimeError) do
          ActiveRecord::Base.transaction(requires_new: true) do
            Live::AssessmentChannel.coalescing do
              Live::AssessmentChannel.coalescing { Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id)) }
              raise "rolled back"
            end
          end
        end
        assert_empty sent_so_far

        Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id))
      end

      assert_equal 1, sent.size
    end

    should "still signal a write that raises outside a transaction, as its events stand" do
      sent = capture_pings do
        assert_raises(RuntimeError) do
          Live::AssessmentChannel.coalescing do
            Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id))
            raise "a later handler failed"
          end
        end
      end

      assert_equal 1, sent.size
    end

    should "keep each thread's block to its own writes" do
      inside = Queue.new
      done = Queue.new
      sent = capture_pings do
        holder = Thread.new do
          Live::AssessmentChannel.coalescing do
            Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id))
            inside << true
            done.pop
          end
        end
        inside.pop
        Thread.new { Live::AssessmentChannel.broadcast_sync(sync_event(tenant_id: @tenant.id)) }.join
        assert_equal 1, sent_so_far.size, "the other thread's write signals at once"
        done << true
        holder.join
      end

      assert_equal 2, sent.size
    end
  end

  private

  # Records each signal sent while the block runs; sent_so_far reads them mid-block.
  def capture_pings
    @pings = []
    lock = Mutex.new
    Turbo::StreamsChannel.stub(:broadcast_replace_to, ->(name, **) { lock.synchronize { @pings << name } }) { yield }
    @pings
  end

  def sent_so_far = @pings.dup

  def forget(person)
    person.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
  end

  def sync_event(tenant_id:)
    PersonDevelopment::Events::ManagerRatingDelegated.new(
      data: {},
      metadata: { tenant_id:, framework_id: @assignment.framework_id, person_id: @assessee.id }
    )
  end
  def entitled_user = @manager
  def parts = @parts
  def rights_check = [ AssessmentPolicy, :show? ]
  def remove_record! = ActsAsTenant.with_tenant(@tenant) { @assignment.destroy! }
end
