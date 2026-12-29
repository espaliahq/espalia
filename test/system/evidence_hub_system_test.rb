# frozen_string_literal: true

require "application_system_test_case"

class EvidenceHubSystemTest < ApplicationSystemTestCase
  include ContrastHelpers

  DESKTOP_SIZE = [ 1400, 1400 ].freeze
  MOBILE_SIZE = [ 375, 812 ].freeze

  setup do
    resize_page_to(*DESKTOP_SIZE)
    @tenant = create(:tenant)
    @report_user = create(:user, password: "password123")
    @peer_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @report = create(:person, tenant: @tenant, email: @report_user.email, name: "Rep")
      @peer = create(:person, tenant: @tenant, email: @peer_user.email, name: "Peer")
      create(:tenant_user, tenant: @tenant, user: @report_user, person: @report, role: :member)
      create(:tenant_user, tenant: @tenant, user: @peer_user, person: @peer, role: :member)

      @framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: @framework_id, name: "Eng")
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Eng")
      role = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
      cat = create(:framework_capability_category, framework_id: @framework_id, name: "Thinking", ordinal: 1)
      @cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: @cap.capability_id, role_id: role.role_id, weight: 1.0)
      create(:framework_behavioural_expectation, capability_id: @cap.capability_id, level_ordinal: 2, description: "x")
      PersonDevelopment::CommandHandler.new.assign_to_framework(@report.id, @framework_id, role.role_id, level.level_id)
    end
  end

  def make_request!
    id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.request_evidence(@report.id, @framework_id, id,
        requested_by_id: @report.id, requestee_person_id: @peer.id,
        capability_stable_id: @cap.stable_id, level_ordinal: 2, message: "Pairing notes?")
    end
    id
  end

  def decline_modal_id(request_id)
    "decline-request-modal-#{request_id}"
  end

  def open_decline_modal(request_id)
    click_selector_with_js_fallback("button[data-modal-target-id='#{decline_modal_id(request_id)}']",
                                    expect_selector: "##{decline_modal_id(request_id)}")
  end

  # The hub replaces itself while still loading when it follows an old anchor,
  # and ChromeDriver can report the abandoned document as a stale element.
  # The browser is already on its way by then, and visiting again would only rerun the race, so the
  # caller's assertions wait for where it lands.
  def visit_self_replacing_page(path)
    visit path
  rescue Selenium::WebDriver::Error::StaleElementReferenceError
    nil
  end

  should "let the requestee respond with evidence" do
    make_request!
    sign_in_as(@peer_user)
    visit evidence_hub_path
    assert_text "Rep asked you for feedback"
    # The card is upfront that the response won't be private to the requester.
    assert_text "Your response is added to Rep's assessment. Rep, their managers or their delegates and workspace admins can read it."

    # Open the unified modal in respond mode, fill it, and submit. JS-dispatch
    # the click so a starved CI event loop can't silently drop it (the trigger is
    # a Stimulus action, not a navigation).
    page.execute_script(
      "document.querySelector(\"button[data-evidence-modal-mode-param='respond']\").click()"
    )
    assert_selector "#evidence-modal-overlay", visible: true
    assert_selector "#evm-content", visible: true
    # The modal repeats the visibility disclosure where the response is written.
    assert_text "Your feedback will be added to Rep's assessment"

    # The valence is a forced choice on every new link — without it the
    # required select blocks requestSubmit.
    page.execute_script(<<~JS)
      const f = document.querySelector("#evidence-modal form");
      f.querySelector("#evm-type").value = "peer_feedback";
      f.querySelector("#evm-title").value = "Incident retro";
      f.querySelector("#evm-content").value = "Strong systems thinking during the incident.";
      f.querySelector("#evm-url").value = "https://slack.example/archives/p1";
      f.querySelector("#evm-valence").value = "strongly_demonstrated";
      f.requestSubmit();
    JS

    assert_text "Feedback provided"
    ActsAsTenant.with_tenant(@tenant) do
      request = EvidenceRequest.last
      assert_equal "responded", request.status
      item = EvidenceItem.find(request.evidence_id)
      assert_equal "Incident retro", item.title
      assert_equal "https://slack.example/archives/p1", item.external_reference.url
      assert_equal "strongly_demonstrated", EvidenceLink.find_by(evidence_id: item.id).valence
    end
  end

  should "block the respond submit until a valence is chosen" do
    make_request!
    sign_in_as(@peer_user)
    visit evidence_hub_path
    assert_text "Rep asked you for feedback"
    page.execute_script(
      "document.querySelector(\"button[data-evidence-modal-mode-param='respond']\").click()"
    )
    assert_selector "#evidence-modal-overlay", visible: true
    assert_selector "#evm-content", visible: true

    # Fill everything EXCEPT the valence — the required valence select
    # keeps the form invalid, so a submit can't fire.
    valid = page.evaluate_script(<<~JS)
      (() => {
        const f = document.querySelector("#evidence-modal form");
        f.querySelector("#evm-type").value = "peer_feedback";
        f.querySelector("#evm-content").value = "Filled but unjudged.";
        return f.checkValidity();
      })()
    JS
    assert_equal false, valid, "form must be invalid until a valence is picked"
    ActsAsTenant.with_tenant(@tenant) { assert_equal "pending", EvidenceRequest.last.status }
  end

  should "let the requester cancel an outgoing request" do
    make_request!
    sign_in_as(@report_user)
    visit evidence_hub_path
    assert_text "You asked Peer for feedback"

    auto_confirm { click_link_with_js_fallback("Cancel request", expect_text: "Request cancelled") }
    ActsAsTenant.with_tenant(@tenant) { assert_equal "cancelled", EvidenceRequest.last.status }
  end

  should "show the request history on an open outgoing card" do
    make_request!
    ActsAsTenant.with_tenant(@tenant) do
      request = EvidenceRequest.last
      PersonDevelopment::CommandHandler.new.remind_evidence_request(
        request.person_id, request.framework_id, request.id, kind: "no_response"
      )
    end

    sign_in_as(@report_user)
    visit evidence_hub_path
    assert_text "You asked Peer for feedback"
    within "[data-testid='request-history']" do
      assert_text(/Requested .* ago/)
      assert_text(/Reminder sent .* ago/)
    end
  end

  should "keep both requests in one thread, each answer after its ask" do
    make_request!
    declined = make_request!
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.decline_evidence_request(
        @report.id, @framework_id, declined, declined_by_id: @peer.id
      )
    end

    sign_in_as(@report_user)
    visit evidence_hub_path
    assert_selector "[data-testid='conversation-row']", count: 1
    kinds = all("[data-testid='conversation-thread'] [data-testid='conversation-message']").map { |m| m["data-kind"] }
    assert_equal %w[request request declined], kinds
    assert_selector "[data-kind='declined'] [data-testid='reply-quote']", text: /You asked on/
  end

  should "let the requestee decline with a reason the requester can read" do
    request_id = make_request!
    sign_in_as(@peer_user)
    visit evidence_hub_path
    assert_no_field "Reason for declining (optional)"

    open_decline_modal(request_id)
    within("##{decline_modal_id(request_id)}") { assert_text "Rep will see your reason." }
    js_fill_in "Reason for declining (optional)", with: "Haven't worked with Rep this quarter"
    click_selector_with_js_fallback("##{decline_modal_id(request_id)} input[type='submit']",
                                    expect_text: "Request declined.")

    sign_in_as(@report_user)
    visit evidence_hub_path
    within("[data-kind='declined']") { assert_text "Haven't worked with Rep this quarter" }
  end

  should "keep a typed decline reason readable in dark mode" do
    request_id = make_request!
    page.driver.browser.execute_cdp(
      "Emulation.setEmulatedMedia", features: [ { name: "prefers-color-scheme", value: "dark" } ]
    )
    sign_in_as(@peer_user)
    visit evidence_hub_path
    open_decline_modal(request_id)
    js_fill_in "Reason for declining (optional)", with: "Haven't worked with Rep this quarter"

    assert_operator rendered_contrast("#decline-reason-#{request_id}"), :>=, 4.5
  ensure
    page.driver.browser.execute_cdp(
      "Emulation.setEmulatedMedia", features: [ { name: "prefers-color-scheme", value: "light" } ]
    )
  end

  should "list feedback the viewer gave without a cell as not yet placed" do
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
        source: "peer", evidence_type: "peer_feedback", content: "Ran the incident call calmly.",
        author_id: @peer.id)
    end
    sign_in_as(@peer_user)
    visit evidence_hub_path
    within("[data-kind='feedback'][data-mine='true']") do
      assert_text "Not placed yet"
      assert_text "About Rep"
    end
    assert_no_text "Lnil"
  end

  should "navigate from authored evidence to its linkage on the assessment" do
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
        capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "self",
        evidence_type: "project_outcome", content: "Shipped the migration", author_id: @report.id, valence: "demonstrated")
    end

    sign_in_as(@report_user)
    visit evidence_hub_path
    assert_text "Shipped the migration"

    # The in-situ link deep-links into the assessment with the linked
    # capability focused; the evidence reads in place in the expanded card.
    click_link_with_js_fallback "View in assessment", expect_text: "Rate yourself to see your score"
    assert_selector "[data-focused='true']", text: "Critical Thinking"
    assert_text "Shipped the migration"
  end

  should "show a manager no feedback about a forgotten report, and so no Edit links" do
    manager_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      manager = create(:person, tenant: @tenant, email: manager_user.email, name: "Morgan Manager")
      create(:tenant_user, tenant: @tenant, user: manager_user, person: manager, role: :member)
      @report.update!(manager: manager)
      PersonDevelopment::CommandHandler.new.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
        capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer", evidence_type: "peer_feedback",
        content: "Paired well on the migration.", author_id: @peer.id, valence: "demonstrated")
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    sign_in_as(manager_user)
    visit evidence_conversation_path(@peer.id, view: "person")
    within("[data-testid='conversation-thread']") do
      assert_text "No feedback with Peer yet"
      assert_no_text "Paired well on the migration."
      assert_no_button "Edit links"
    end
  end

  should "offer the author Withdraw but not Edit on feedback about a forgotten person" do
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
        source: "peer", evidence_type: "peer_feedback", content: "Kept the retro on time.", author_id: @peer.id)
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    sign_in_as(@peer_user)
    visit evidence_conversation_path(@report.id)
    within("[data-testid='conversation-thread']") do
      assert_text "Kept the retro on time."
      assert_no_button "Edit"
    end

    auto_confirm { click_button_with_js_fallback("Withdraw", expect_text: "Feedback withdrawn.") }
    assert_no_text "Kept the retro on time."
  end

  should "offer no Give or Ask in a thread with a forgotten person" do
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
        source: "peer", evidence_type: "peer_feedback", content: "Kept the retro on time.", author_id: @peer.id)
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    sign_in_as(@peer_user)
    visit evidence_conversation_path(@report.id)
    within("[data-conversation-thread-target='composer']") do
      assert_text "A former member takes no new feedback."
      assert_no_button
    end
  end

  should "show a request about a forgotten person as closed, with nothing of what was asked" do
    request_id = make_request!
    ActsAsTenant.with_tenant(@tenant) do
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    sign_in_as(@peer_user)
    visit evidence_conversation_path(@report.id)
    within("##{EvidenceRequest.dom_id(request_id)}") do
      assert_text "Request closed. Nobody needs to answer it."
      assert_no_text "Pairing notes?"
      assert_no_text "About"
      assert_no_text "Waiting on"
      assert_no_button "Respond"
      assert_no_button "Decline"
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |width, size|
    should "show the requester what they asked once the person asked is forgotten, on #{width}" do
      resize_page_to(*size)
      request_id = make_request!
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.close_evidence_request_for_forgotten_requestee(@report.id, @framework_id,
          request_id, requestee_person_id: @peer.id)
        @peer.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end

      sign_in_as(@report_user)
      visit evidence_conversation_path(@peer.id)
      within("##{EvidenceRequest.dom_id(request_id)}") do
        assert_text "Pairing notes?"
        assert_text "The person asked can no longer answer."
        assert_no_text "Waiting on"
        assert_no_button
        assert_no_link "Cancel request"
      end
      assert_no_sideways_overflow
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |width, size|
    should "refuse a request cancelled after the page loaded, before anything is typed, on #{width}" do
      resize_page_to(*size)
      request_id = make_request!
      sign_in_as(@peer_user)
      visit evidence_hub_path
      assert_text "Rep asked you for feedback"
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.cancel_evidence_request(@report.id, @framework_id, request_id,
          cancelled_by_id: @report.id)
      end

      page.execute_script(
        "document.querySelector(\"button[data-evidence-modal-mode-param='respond']\").click()"
      )
      assert_selector "#evidence-modal-overlay", visible: true
      within("[data-testid='evidence-modal-refusal']") do
        assert_text "This request can't be answered"
        assert_text "It was cancelled."
        assert_no_selector "textarea"
      end
      assert_no_selector "#evm-content"
      assert_no_sideways_overflow
      click_button "Close", match: :first
      assert_no_selector "#evidence-modal-overlay", visible: true
    end
  end

  should "offer the requester Cancel but no Nudge once the person asked is forgotten" do
    request_id = make_request!
    ActsAsTenant.with_tenant(@tenant) do
      EvidenceRequest.find(request_id).update_column(:requested_at, 3.days.ago)
      @peer.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    sign_in_as(@report_user)
    visit evidence_conversation_path(@peer.id)
    within("##{EvidenceRequest.dom_id(request_id)}") do
      assert_text "Waiting on Former member"
      assert_link "Cancel request"
      assert_no_button "Send a nudge"
    end
  end

  should "let the requester nudge a stale open request" do
    make_request!
    ActsAsTenant.with_tenant(@tenant) do
      EvidenceRequest.last.update_column(:requested_at, 3.days.ago)
    end

    sign_in_as(@report_user)
    visit evidence_hub_path
    assert_text "You asked Peer for feedback"
    click_button_with_js_fallback "Send a nudge", expect_text: "Nudge sent to Peer"
    within "[data-testid='request-history']" do
      assert_text(/Nudged by you .* ago/)
    end
    ActsAsTenant.with_tenant(@tenant) do
      assert_equal "manual", EvidenceRequest.last.reminder_history.sole["kind"]
    end
  end

  context "conversations" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @lead = create(:person, tenant: @tenant, name: "Lena Lead")
        handler = PersonDevelopment::CommandHandler.new
        (1..12).each do |n|
          travel_to(n.hours.ago) do
            handler.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
              capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer", valence: "demonstrated",
              evidence_type: "peer_feedback", content: "Pairing note #{13 - n}.", author_id: @peer.id)
          end
        end
        travel_to(2.days.ago) do
          handler.record_evidence(@report.id, @framework_id, SecureRandom.uuid_v7,
            capability_stable_id: @cap.stable_id, level_ordinal: 2, source: "peer", valence: "demonstrated",
            evidence_type: "peer_feedback", content: "From Lena.", author_id: @lead.id)
        end
      end
    end

    should "open the newest thread on its newest message, on desktop" do
      sign_in_as(@report_user)
      visit evidence_hub_path
      assert_selector "[data-testid='conversation-row']", count: 2
      assert_equal [ @peer.id, @lead.id ], all("[data-testid='conversation-row']").map { |r| r["data-person-id"] }
      wait_for_stimulus "conversation-thread"
      at_bottom = page.evaluate_script(<<~JS)
        (() => {
          const body = document.querySelector("[data-conversation-thread-target='body']");
          return body.scrollHeight > body.clientHeight && body.scrollTop + body.clientHeight >= body.scrollHeight - 2;
        })()
      JS
      assert at_bottom, "the thread should open scrolled to its newest message"
    end

    should "narrow the list to the names typed" do
      sign_in_as(@report_user)
      visit evidence_hub_path
      wait_for_stimulus "conversation-search"
      js_fill_in "Search people", with: "len"
      assert_selector "[data-testid='conversation-row']", count: 1
      assert_selector "[data-testid='conversation-row'][data-person-id='#{@lead.id}']"
      js_fill_in "Search people", with: "zzz"
      assert_text "No one matches that name."
    end

    should "show the list, then the thread on its own screen, on mobile" do
      resize_page_to(*MOBILE_SIZE)
      sign_in_as(@report_user)
      visit evidence_hub_path
      assert_selector "[data-testid='conversation-list']", visible: true
      assert_no_selector "[data-testid='conversation-thread']", visible: true

      click_selector_with_js_fallback("[data-testid='conversation-row'][data-person-id='#{@lead.id}']",
                                      expect_selector: "[data-testid='conversation-thread'] h2")
      assert_selector "[data-testid='conversation-thread'] h2", text: "Lena Lead", visible: true
      assert_no_selector "[data-testid='conversation-list']", visible: true
      assert_no_selector "#needs-you", visible: true
      assert_no_sideways_overflow

      click_link_with_js_fallback "Conversations", expect_text: "What needs you"
      assert_selector "[data-testid='conversation-list']", visible: true
    end

    should "keep a long thread's header on screen as it scrolls, on mobile" do
      resize_page_to(*MOBILE_SIZE)
      sign_in_as(@report_user)
      visit evidence_conversation_path(@peer.id)
      assert_selector "[data-testid='conversation-header']", text: "Peer", visible: true
      assert page.evaluate_script("document.documentElement.scrollHeight > window.innerHeight * 2"), "the thread should be long"

      page.execute_script("window.scrollTo(0, document.documentElement.scrollHeight / 2)")
      header_top = page.evaluate_script(
        "document.querySelector(\"[data-testid='conversation-header']\").getBoundingClientRect().top"
      )
      assert_operator header_top, :>=, 0, "the header, with its way back, should stay on screen"
    end

    should "gather what's about the viewer under About me, on desktop" do
      sign_in_as(@report_user)
      visit evidence_hub_path
      assert_selector "[data-testid='group-person'][aria-current='page']"

      click_link_with_js_fallback "About me", expect_selector: "[data-testid='group-report'][aria-current='page']"
      assert_selector "[data-testid='conversation-row']", count: 1, text: "About you"
      assert_selector "[data-testid='conversation-thread'] h2", text: "About you"
      assert_selector "[data-testid='conversation-thread']", text: "From Lena."
      assert_selector "[data-testid='conversation-thread']", text: "Pairing note 12."
    end

    should "open About me on its own screen, on mobile" do
      resize_page_to(*MOBILE_SIZE)
      sign_in_as(@report_user)
      visit evidence_hub_path(view: "report")
      assert_selector "[data-testid='conversation-list']", visible: true

      click_selector_with_js_fallback("[data-testid='conversation-row'][data-person-id='#{@report.id}']",
                                      expect_selector: "[data-testid='conversation-thread'] h2")
      assert_selector "[data-testid='conversation-thread'] h2", text: "About you", visible: true
      assert_text "Ask someone for feedback about you"
      assert_no_sideways_overflow
    end

    should "follow an old notification anchor to the thread that holds the item" do
      item_id = ActsAsTenant.with_tenant(@tenant) { EvidenceItem.find_by!(content: "From Lena.").id }
      sign_in_as(@report_user)
      visit_self_replacing_page "#{evidence_hub_path}##{EvidenceItem.dom_id(item_id)}"
      assert_selector "[data-testid='conversation-thread'] h2", text: "About you"
      assert_current_path evidence_report_conversation_path(@report.id)
      assert_equal "##{EvidenceItem.dom_id(item_id)}", page.evaluate_script("window.location.hash")
    end
  end
end
