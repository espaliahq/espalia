# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class AssessmentCycles::EnrollmentsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @admin_user = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @admin_person = create(:person, tenant: @tenant, email: @admin_user.email, name: "Admin User")
      create(:tenant_user, tenant: @tenant, user: @admin_user, person: @admin_person, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)

      @framework_id = SecureRandom.uuid_v7
      @framework = create(:framework_state,
        framework_id: @framework_id,
        name: "Engineering Growth",
        current_published_version: 1
      )
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Engineering")
      @role = create(:framework_role,
        role_family_id: rf.role_family_id, name: "Software Engineer", code: "E", track: "ic")
      @level = create(:framework_level, role_id: @role.role_id, ordinal: 2, title: "Mid", code: "E2")

      @assigned_person = create(:person, tenant: @tenant, name: "Assigned", email: "assigned@example.com")
      @other_assigned = create(:person, tenant: @tenant, name: "Other", email: "other@example.com")
      @unassigned_person = create(:person, tenant: @tenant, name: "Unassigned", email: "unassigned@example.com")

      # Both assignments must happen BEFORE the cycle is defined, otherwise
      # AssessmentCycles::SyncHandlers::AutoEnrollNewAssignments would fire
      # and auto-enroll them — leaving zero eligible people for bulk tests.
      PersonDevelopment::CommandHandler.new.assign_to_framework(
        @assigned_person.id, @framework_id, @role.role_id, @level.level_id
      )
      PersonDevelopment::CommandHandler.new.assign_to_framework(
        @other_assigned.id, @framework_id, @role.role_id, @level.level_id
      )

      @cycle_id = SecureRandom.uuid_v7
      AssessmentCycles::CommandHandler.new.define_cycle(
        @cycle_id, @framework_id, "Q1 2026", "regular", 1
      )
      @cycle = AssessmentCycle.find_by!(cycle_id: @cycle_id)
    end
  end

  context "as tenant admin" do
    context "POST enrollments" do
      should "enroll a person assigned to the framework" do
        sign_in @admin_user
        assert_difference -> { AssessmentCycleEnrollment.count }, 1 do
          post assessment_cycle_enrollments_path(@cycle), params: {
            enrollment: { person_id: @assigned_person.id }
          }
        end
        assert_redirected_to assessment_cycle_path(@cycle)

        ActsAsTenant.with_tenant(@tenant) do
          participant = AssessmentCycleEnrollment.find_by(
            cycle_id: @cycle_id, person_id: @assigned_person.id
          )
          assert_not_nil participant
          assert_equal "enrolled", participant.status
        end
      end

      should "reject enrollment for a person not assigned to the framework" do
        sign_in @admin_user
        assert_no_difference -> { AssessmentCycleEnrollment.count } do
          post assessment_cycle_enrollments_path(@cycle), params: {
            enrollment: { person_id: @unassigned_person.id }
          }
        end
        assert_redirected_to assessment_cycle_path(@cycle)
        follow_redirect!
        assert_match(/not yet assigned|Person not yet assigned/i, flash[:alert].to_s)
      end

      should "allow re-enrolling a person after unenroll" do
        # Enroll then unenroll via the domain layer, then exercise the POST
        # path that was previously 500ing on the unique index violation.
        ActsAsTenant.with_tenant(@tenant) do
          AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @assigned_person.id)
          AssessmentCycles::CommandHandler.new.unenroll(@cycle_id, @assigned_person.id, "manual")
        end

        sign_in @admin_user
        post assessment_cycle_enrollments_path(@cycle), params: {
          enrollment: { person_id: @assigned_person.id }
        }

        assert_redirected_to assessment_cycle_path(@cycle)
        follow_redirect!
        assert_match(/Person enrolled/, flash[:notice].to_s)

        ActsAsTenant.with_tenant(@tenant) do
          rows = AssessmentCycleEnrollment.where(
            cycle_id: @cycle_id, person_id: @assigned_person.id
          )
          assert_equal 1, rows.count
          participant = rows.first
          assert_equal "enrolled", participant.status
          assert_nil participant.withdrawn_at
          assert_nil participant.withdrawal_reason
        end
      end
    end

    context "POST enrollments/bulk" do
      should "enroll every eligible person via the background job" do
        sign_in @admin_user
        assert_difference -> { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).count }, 2 do
          perform_enqueued_jobs only: AssessmentCycles::BulkEnrollmentJob do
            post bulk_assessment_cycle_enrollments_path(@cycle)
          end
        end
        assert_redirected_to assessment_cycle_path(@cycle)
        follow_redirect!
        assert_match(/Enrolling 2 eligible people in the background/, flash[:notice].to_s)

        ActsAsTenant.with_tenant(@tenant) do
          assert AssessmentCycleEnrollment.find_by(cycle_id: @cycle_id, person_id: @assigned_person.id)
          assert AssessmentCycleEnrollment.find_by(cycle_id: @cycle_id, person_id: @other_assigned.id)
        end
      end

      should "stamp system provenance on the enrollment events and notify the outcome" do
        sign_in @admin_user
        perform_enqueued_jobs only: AssessmentCycles::BulkEnrollmentJob do
          post bulk_assessment_cycle_enrollments_path(@cycle)
        end

        stream = ActsAsTenant.with_tenant(@tenant) do
          EventStreamNaming.assessment_cycle_stream(@cycle_id)
        end
        enrolled_event = Rails.configuration.event_store.read.stream(stream).to_a
          .find { |e| e.is_a?(AssessmentCycles::Events::PersonEnrolled) }
        assert_equal "system", enrolled_event.metadata[:acting_via],
          "bulk-enrollment events must carry provenance (AuditMetadata.wrap_event_store)"
        assert enrolled_event.metadata[:correlation_id].present?

        notification = @admin_user.notifications.reload.last
        assert_not_nil notification, "the enrolling admin must be told the outcome"
        assert_match(/Enrolled 2 people/, notification.inbox_body)
      end

      should "enroll the rest, then a person whose assessment was rebuilding, once each, and tell the admin once" do
        sign_in @admin_user
        post bulk_assessment_cycle_enrollments_path(@cycle)
        stream = EventStreamNaming.person_development_stream(@assigned_person.id, @framework_id, tenant: @tenant)

        while_rebuilding_stream(stream) do
          assert_enqueued_jobs(1, only: AssessmentCycles::BulkEnrollmentJob) do
            perform_enqueued_jobs(only: AssessmentCycles::BulkEnrollmentJob)
          end
        end
        enrolled = -> { ActsAsTenant.with_tenant(@tenant) { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).pluck(:person_id) } }
        assert_equal [ @other_assigned.id ], enrolled.call
        assert_empty @admin_user.notifications.reload

        perform_enqueued_jobs(only: AssessmentCycles::BulkEnrollmentJob)

        assert_equal [ @assigned_person.id, @other_assigned.id ].sort, enrolled.call.sort
        cycle_stream = EventStreamNaming.assessment_cycle_stream(@cycle_id, tenant: @tenant)
        assert_equal 2, Rails.configuration.event_store.read.stream(cycle_stream).of_type(AssessmentCycles::Events::PersonEnrolled).count
        assert_equal 1, @admin_user.notifications.reload.count
        assert_match(/Enrolled 2 people/, @admin_user.notifications.last.inbox_body)
        assert_no_enqueued_jobs only: AssessmentCycles::BulkEnrollmentJob
      end

      should "retry only the person it left while rebuilding, not one enrolled and then withdrawn meanwhile" do
        stream = EventStreamNaming.person_development_stream(@assigned_person.id, @framework_id, tenant: @tenant)
        while_rebuilding_stream(stream) do
          AssessmentCycles::BulkEnrollmentJob.perform_now(@cycle, enrolled_by: @admin_person.id)
        end
        ActsAsTenant.with_tenant(@tenant) { AssessmentCycles::CommandHandler.new.unenroll(@cycle_id, @other_assigned.id, "manual") }

        perform_enqueued_jobs(only: AssessmentCycles::BulkEnrollmentJob)

        statuses = ActsAsTenant.with_tenant(@tenant) { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).pluck(:person_id, :status).to_h }
        assert_equal({ @assigned_person.id => "enrolled", @other_assigned.id => "withdrawn" }, statuses)
        assert_match(/Enrolled 2 people/, @admin_user.notifications.reload.last.inbox_body)
      end

      should "report as skipped a person still rebuilding after an hour of tries, and stop" do
        stream = EventStreamNaming.person_development_stream(@assigned_person.id, @framework_id, tenant: @tenant)

        while_rebuilding_stream(stream) do
          assert_no_enqueued_jobs(only: AssessmentCycles::BulkEnrollmentJob) do
            AssessmentCycles::BulkEnrollmentJob.perform_now(@cycle, enrolled_by: @admin_person.id,
              tries_before: AssessmentCycles::BulkEnrollmentJob::RETRY_ATTEMPTS - 1)
          end
        end

        enrolled = ActsAsTenant.with_tenant(@tenant) { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).pluck(:person_id) }
        assert_equal [ @other_assigned.id ], enrolled
        assert_match(/Enrolled 1 person.*Skipped 1: #{@assigned_person.name}\.\z/, @admin_user.notifications.reload.last.inbox_body)
      end

      ApplicationJob::ENQUEUE_ERRORS.each do |error|
        should "report the people it deferred as skipped, and tell the admin, when the queue raises #{error} for its retry" do
          stream = EventStreamNaming.person_development_stream(@assigned_person.id, @framework_id, tenant: @tenant)
          refuse = ->(*) { raise error, "the queue is down" }

          reported = capture_error_reports(error) do
            AssessmentCycles::BulkEnrollmentJob.queue_adapter.stub(:enqueue_at, refuse) do
              while_rebuilding_stream(stream) do
                AssessmentCycles::BulkEnrollmentJob.perform_now(@cycle, enrolled_by: @admin_person.id)
              end
            end
          end

          enrolled = ActsAsTenant.with_tenant(@tenant) { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).pluck(:person_id) }
          assert_equal [ @other_assigned.id ], enrolled
          assert_equal 1, @admin_user.notifications.reload.count
          assert_match(/Enrolled 1 person.*Skipped 1: #{@assigned_person.name}\.\z/, @admin_user.notifications.last.inbox_body)
          assert_equal [ "the queue is down" ], reported.map(&:error).map(&:message)
        end
      end

      should "name a person an earlier run skipped once, and not try them again" do
        AssessmentCycles::BulkEnrollmentJob.perform_now(@cycle, enrolled_by: @admin_person.id, skipped_before: [ @other_assigned.id ])

        enrolled = ActsAsTenant.with_tenant(@tenant) { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).pluck(:person_id) }
        assert_equal [ @assigned_person.id ], enrolled
        assert_match(/Enrolled 1 person.*Skipped 1: #{@other_assigned.name}\.\z/, @admin_user.notifications.reload.last.inbox_body)
      end

      should "skip already-enrolled people without erroring" do
        ActsAsTenant.with_tenant(@tenant) do
          AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @assigned_person.id)
        end

        sign_in @admin_user
        assert_difference -> { AssessmentCycleEnrollment.where(cycle_id: @cycle_id).count }, 1 do
          perform_enqueued_jobs only: AssessmentCycles::BulkEnrollmentJob do
            post bulk_assessment_cycle_enrollments_path(@cycle)
          end
        end
        follow_redirect!
        assert_match(/Enrolling 1 eligible person in the background/, flash[:notice].to_s)
      end

      should "report no eligible people (and enqueue nothing) when everyone is enrolled" do
        ActsAsTenant.with_tenant(@tenant) do
          AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @assigned_person.id)
          AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @other_assigned.id)
        end

        sign_in @admin_user
        assert_no_enqueued_jobs only: AssessmentCycles::BulkEnrollmentJob do
          post bulk_assessment_cycle_enrollments_path(@cycle)
        end
        follow_redirect!
        assert_match(/No eligible people/, flash[:alert].to_s)
      end
    end

    context "DELETE enrollments/:id" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @assigned_person.id)
          @participant = AssessmentCycleEnrollment.find_by!(
            cycle_id: @cycle_id, person_id: @assigned_person.id
          )
        end
      end

      should "withdraw the participant as a manual removal, whatever reason is posted" do
        sign_in @admin_user
        delete assessment_cycle_enrollment_path(@cycle, @participant), params: { reason: "she asked to leave" }

        assert_redirected_to assessment_cycle_path(@cycle)
        ActsAsTenant.with_tenant(@tenant) do
          assert_equal "withdrawn", @participant.reload.status
          assert_equal "manual", @participant.withdrawal_reason
        end
      end
    end
  end

  context "as tenant member" do
    should "deny POST enrollments" do
      sign_in @member_user
      post assessment_cycle_enrollments_path(@cycle), params: {
        enrollment: { person_id: @assigned_person.id }
      }
      assert_redirected_to root_path
    end

    should "deny POST enrollments/bulk" do
      sign_in @member_user
      post bulk_assessment_cycle_enrollments_path(@cycle)
      assert_redirected_to root_path
      assert_equal 0, AssessmentCycleEnrollment.where(cycle_id: @cycle_id).count
    end

    should "deny DELETE enrollments" do
      ActsAsTenant.with_tenant(@tenant) do
        AssessmentCycles::CommandHandler.new.enroll(@cycle_id, @assigned_person.id)
        @participant = AssessmentCycleEnrollment.find_by!(
          cycle_id: @cycle_id, person_id: @assigned_person.id
        )
      end

      sign_in @member_user
      delete assessment_cycle_enrollment_path(@cycle, @participant)
      assert_redirected_to root_path
    end
  end

  private

  def sign_in(user)
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end
end
