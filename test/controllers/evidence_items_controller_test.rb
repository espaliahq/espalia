# frozen_string_literal: true

require "test_helper"

class EvidenceItemsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @author_user = create(:user, password: "password123")
    @other_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @author = create(:person, tenant: @tenant, email: @author_user.email, name: "Author")
      @other = create(:person, tenant: @tenant, email: @other_user.email, name: "Other")
      create(:tenant_user, tenant: @tenant, user: @author_user, person: @author, role: :member)
      create(:tenant_user, tenant: @tenant, user: @other_user, person: @other, role: :member)

      @framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: @framework_id, name: "Eng")
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Eng")
      role = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
      cat = create(:framework_capability_category, framework_id: @framework_id, name: "Thinking", ordinal: 1)
      @cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      @cap2 = create(:framework_capability, category_id: cat.category_id, name: "Systems Thinking")
      [ @cap, @cap2 ].each do |cap|
        create(:framework_capability_role_binding, capability_id: cap.capability_id, role_id: role.role_id, weight: 1.0)
        create(:framework_behavioural_expectation, capability_id: cap.capability_id, level_ordinal: 2, description: "x")
      end

      handler = PersonDevelopment::CommandHandler.new
      handler.assign_to_framework(@author.id, @framework_id, role.role_id, level.level_id)
      @evidence_id = SecureRandom.uuid_v7
      handler.record_evidence(@author.id, @framework_id, @evidence_id,
        capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "self",
        evidence_type: "project_outcome", content: "Original content", author_id: @author.id, valence: "demonstrated")
    end
  end

  context "GET /evidence (authored section)" do
    should "list the author's evidence with edit + withdraw affordances" do
      sign_in @author_user
      get evidence_hub_path
      assert_response :success
      assert_select "[data-kind='feedback'][data-mine='true']", text: /Original content/
      assert_select "form[action=?]", evidence_item_path(@evidence_id)
    end

    should "deep-link authored evidence to its first linkage on a viewable assessment" do
      sign_in @author_user
      get evidence_hub_path
      assert_select "a[href=?]",
        assessment_path(author_assignment, capability: @cap.stable_id, level_ordinal: 2),
        text: "View in assessment"
    end

    should "point the in-situ link at the earliest ACTIVE linkage when the origin link was removed" do
      ActsAsTenant.with_tenant(@tenant) do
        handler = PersonDevelopment::CommandHandler.new
        handler.add_evidence_link(@author.id, @framework_id, @evidence_id,
          capability_stable_id: @cap2.stable_id, level_ordinal: 2, linked_by_id: @author.id, valence: "demonstrated")
        handler.remove_evidence_link(@author.id, @framework_id, @evidence_id,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, removed_by_id: @author.id)
      end
      sign_in @author_user
      get evidence_hub_path
      assert_select "a[href=?]",
        assessment_path(author_assignment, capability: @cap2.stable_id, level_ordinal: 2),
        text: "View in assessment"
    end

    should "not render the in-situ link for evidence on an assessment the viewer may not see" do
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.record_evidence(@author.id, @framework_id, SecureRandom.uuid_v7,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer",
          evidence_type: "peer_feedback", content: "Peer-authored feedback", author_id: @other.id, valence: "demonstrated")
      end
      sign_in @other_user
      get evidence_hub_path
      assert_response :success
      assert_match "Peer-authored feedback", response.body
      assert_no_match "View in assessment", response.body
    end
  end

  context "GET /evidence/with/:person_id as a tenant admin who gave feedback" do
    setup do
      ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(user: @other_user).update!(role: :admin) }
    end

    should "drop the in-situ link and Edit from feedback about someone since forgotten, and keep Withdraw" do
      feedback_id = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.record_evidence(@author.id, @framework_id, feedback_id,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer",
          evidence_type: "peer_feedback", content: "Peer-authored feedback", author_id: @other.id, valence: "demonstrated")
      end
      feedback = "##{EvidenceItem.dom_id(feedback_id)}"
      sign_in @other_user
      get evidence_conversation_path(@author.id)
      assert_select "#{feedback} a[href=?]", assessment_path(author_assignment, capability: @cap.stable_id, level_ordinal: 2),
        text: "View in assessment"
      assert_select "#{feedback} button", text: "Edit"

      @author.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      get evidence_conversation_path(@author.id)

      assert_select feedback, text: /Peer-authored feedback/
      assert_select "#{feedback} a", text: "View in assessment", count: 0
      assert_select "#{feedback} button", text: "Edit", count: 0
      assert_select "#{feedback} form[action=?]", evidence_item_path(feedback_id)
    end
  end

  context "POST /evidence_items" do
    setup do
      @assignment = ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.for_person(@author.id).first }
    end

    should "record volunteered feedback unplaced when no row is staged" do
      sign_in @other_user
      post evidence_items_path, params: { return_to: "hub", evidence: {
        assignment_id: @assignment.id, evidence_type: "peer_feedback", content: "Ran the incident call calmly."
      } }
      assert_redirected_to evidence_hub_path
      assert_equal "Feedback recorded — not yet placed on a capability.", flash[:notice]
      ActsAsTenant.with_tenant(@tenant) do
        item = EvidenceItem.unplaced.for_person(@author.id).sole
        assert_equal @other.id, item.author_id
        assert_equal "peer", item.source
      end
    end

    should "place volunteered feedback on the staged rows, first row leading" do
      sign_in @other_user
      first, second = "#{@cap.stable_id}|2", "#{@cap2.stable_id}|2"
      post evidence_items_path, params: { return_to: "hub", evidence: {
        assignment_id: @assignment.id, evidence_type: "peer_feedback", content: "Weighs options well.",
        desired_links: [ first, second ],
        link_valences: { first => "demonstrated", second => "growth_area" }
      } }
      assert_redirected_to evidence_hub_path
      assert_equal "Feedback recorded.", flash[:notice]
      ActsAsTenant.with_tenant(@tenant) do
        item = EvidenceItem.active.where(author_id: @other.id).sole
        assert_equal @cap.stable_id, item.capability_stable_id
        assert_equal 2, EvidenceLink.active.where(evidence_id: item.id).count
      end
    end

    should "refuse a malformed primary cell rather than reading it as unplaced" do
      sign_in @other_user
      post evidence_items_path, params: { return_to: "hub", evidence: {
        assignment_id: @assignment.id, evidence_type: "peer_feedback", content: "x", primary_cell: "garbage"
      } }
      assert_redirected_to evidence_hub_path
      assert_match(/primary cell/, flash[:alert])
      ActsAsTenant.with_tenant(@tenant) { assert_empty EvidenceItem.where(author_id: @other.id) }
    end

    should "refuse a staged row with no valence before writing anything" do
      sign_in @other_user
      post evidence_items_path, params: { return_to: "hub", evidence: {
        assignment_id: @assignment.id, evidence_type: "peer_feedback", content: "x",
        desired_links: [ "#{@cap.stable_id}|2" ]
      } }
      assert_redirected_to evidence_hub_path
      assert_match(/Select what the feedback says/, flash[:alert])
      ActsAsTenant.with_tenant(@tenant) { assert_empty EvidenceItem.where(author_id: @other.id) }
    end
  end

  context "PATCH /evidence_items/:id" do
    should "return to the hub's whole-org view when the edit came from it" do
      sign_in @author_user
      cell = "#{@cap.stable_id}|2"
      patch evidence_item_path(@evidence_id),
        params: { return_to: "hub", evidence: { evidence_id: @evidence_id, primary_cell: cell, desired_links: [ cell ],
                                                evidence_type: "project_outcome", content: "Revised content" } },
        headers: { "Referer" => "http://www.example.com#{evidence_hub_path(place: "org")}" }
      assert_redirected_to evidence_hub_path(place: "org")
    end

    should "let the author edit their evidence" do
      sign_in @author_user
      cell = "#{@cap.stable_id}|2"
      patch evidence_item_path(@evidence_id), params: { return_to: "hub", evidence: {
        evidence_id: @evidence_id, primary_cell: cell, desired_links: [ cell ],
        evidence_type: "project_outcome", content: "Revised content", title: "Now titled"
      } }
      assert_redirected_to evidence_hub_path
      ActsAsTenant.with_tenant(@tenant) do
        item = EvidenceItem.find(@evidence_id)
        assert_equal "Revised content", item.content
        assert_equal "Now titled", item.title
      end
    end

    should "keep where an imported item was given when its author edits the text" do
      imported = SecureRandom.uuid_v7
      reference = { "system" => "chip", "external_id" => "c-1", "url" => "https://chip.example.com/f/1",
                    "metadata" => { "given_at" => "2026-10-18T03:12:44Z", "notified" => [ "recipient" ] } }
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.record_evidence(@author.id, @framework_id, imported,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "self", evidence_type: "observation",
          content: "From Chip", author_id: @author.id, valence: "demonstrated", external_reference: reference)
      end
      sign_in @author_user
      cell = "#{@cap.stable_id}|2"
      patch evidence_item_path(imported), params: { return_to: "hub", evidence: {
        evidence_id: imported, desired_links: [ cell ], evidence_type: "observation", content: "Edited here"
      } }

      ActsAsTenant.with_tenant(@tenant) do
        item = EvidenceItem.find(imported)
        assert_equal "Edited here", item.content
        assert_equal reference, item.external_reference.as_json.compact
      end
    end

    should "store nothing when the save changes a forgotten person's links" do
      peer_item = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.record_evidence(@author.id, @framework_id, peer_item,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer", evidence_type: "peer_feedback",
          content: "Before", author_id: @other.id, valence: "demonstrated")
        @author.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end
      sign_in @other_user
      first, second = "#{@cap.stable_id}|2", "#{@cap2.stable_id}|2"
      patch evidence_item_path(peer_item), params: { return_to: "hub", evidence: {
        evidence_id: peer_item, desired_links: [ first, second ], link_valences: { second => "demonstrated" },
        evidence_type: "peer_feedback", content: "After"
      } }

      assert_redirected_to evidence_hub_path
      assert_equal "this person has been forgotten", flash[:alert]
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal "Before", EvidenceItem.find(peer_item).content
        assert_equal [ [ @cap.stable_id, 2 ] ], EvidenceLink.active.where(evidence_id: peer_item).pluck(:capability_stable_id, :level_ordinal)
      end
    end

    should "deny a non-author" do
      sign_in @other_user
      cell = "#{@cap.stable_id}|2"
      patch evidence_item_path(@evidence_id), params: { return_to: "hub", evidence: {
        evidence_id: @evidence_id, primary_cell: cell, desired_links: [ cell ],
        evidence_type: "project_outcome", content: "Hijacked"
      } }
      assert_redirected_to root_path
      ActsAsTenant.with_tenant(@tenant) { assert_equal "Original content", EvidenceItem.find(@evidence_id).content }
    end
  end

  context "DELETE /evidence_items/:id (withdraw)" do
    should "let the author withdraw their evidence" do
      sign_in @author_user
      delete evidence_item_path(@evidence_id)
      assert_redirected_to evidence_hub_path
      ActsAsTenant.with_tenant(@tenant) { assert_equal "withdrawn", EvidenceItem.find(@evidence_id).link_status }
    end

    should "deny a non-author non-admin" do
      sign_in @other_user
      delete evidence_item_path(@evidence_id)
      assert_redirected_to root_path
      ActsAsTenant.with_tenant(@tenant) { assert_equal "active", EvidenceItem.find(@evidence_id).link_status }
    end

    context "about a forgotten person" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @peer_evidence_id = SecureRandom.uuid_v7
          PersonDevelopment::CommandHandler.new.record_evidence(@author.id, @framework_id, @peer_evidence_id,
            source: "peer", evidence_type: "peer_feedback", content: "Calm on the call.", author_id: @other.id)
          @author.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
        end
      end

      should "let its author withdraw it without a reason" do
        sign_in @other_user
        delete evidence_item_path(@peer_evidence_id)

        assert_equal "Feedback withdrawn.", flash[:notice]
        ActsAsTenant.with_tenant(@tenant) { assert_nil EvidenceItem.find(@peer_evidence_id).withdrawal_reason }
      end

      should "refuse a withdrawal that carries a reason" do
        sign_in @other_user
        delete evidence_item_path(@peer_evidence_id), params: { evidence: { reason: "Wrong person." } }

        assert_equal "feedback about a former member is withdrawn without a reason", flash[:alert]
        ActsAsTenant.with_tenant(@tenant) { assert_not EvidenceItem.find(@peer_evidence_id).withdrawn? }
      end
    end

    context "about a person offboarded, then forgotten" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @peer_evidence_id = SecureRandom.uuid_v7
          handler = PersonDevelopment::CommandHandler.new
          handler.record_evidence(@author.id, @framework_id, @peer_evidence_id,
            source: "peer", evidence_type: "peer_feedback", content: "Calm on the call.", author_id: @other.id)
          handler.offboard_from_framework(@author.id, @framework_id)
          @author.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
        end
      end

      should "let its author withdraw it, with no assignment left" do
        sign_in @other_user
        delete evidence_item_path(@peer_evidence_id)

        assert_equal "Feedback withdrawn.", flash[:notice]
        ActsAsTenant.with_tenant(@tenant) { assert EvidenceItem.find(@peer_evidence_id).withdrawn? }
      end

      should "refuse an admin who isn't its author" do
        admin_user = create(:user, password: "password123")
        ActsAsTenant.with_tenant(@tenant) do
          admin = create(:person, tenant: @tenant, email: admin_user.email, name: "Admin")
          create(:tenant_user, tenant: @tenant, user: admin_user, person: admin, role: :admin)
        end
        sign_in admin_user
        delete evidence_item_path(@peer_evidence_id)

        assert_equal "only its author can withdraw feedback about a former member", flash[:alert]
        ActsAsTenant.with_tenant(@tenant) { assert_not EvidenceItem.find(@peer_evidence_id).withdrawn? }
      end
    end
  end

  private

  def author_assignment
    ActsAsTenant.with_tenant(@tenant) do
      PersonFrameworkAssignment.find_by!(person_id: @author.id, framework_id: @framework_id)
    end
  end
end
