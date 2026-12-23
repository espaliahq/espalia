# frozen_string_literal: true

require "test_helper"
require_relative "../support/rebuild_lock"

class FrameworksControllerTest < ActionDispatch::IntegrationTest
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @user)

      framework_id = SecureRandom.uuid_v7
      @framework = create(:framework_state, framework_id: framework_id, name: "Engineering Growth")

      # Create role family with IC and management roles
      rf = create(:framework_role_family, framework_id: framework_id, name: "Engineering")
      @ic_role = create(:framework_role,
        role_family_id: rf.role_family_id, name: "Software Engineer", code: "E", track: "ic")
      create(:framework_level, role_id: @ic_role.role_id, ordinal: 1, title: "E1", code: "E1")

      @mgmt_role = create(:framework_role,
        role_family_id: rf.role_family_id, name: "Eng Manager", code: "EM", track: "management")
      create(:framework_level, role_id: @mgmt_role.role_id, ordinal: 1, title: "EM1", code: "EM1")

      # Create capability with binding and expectation
      cat = create(:framework_capability_category, framework_id: framework_id, name: "Thinking", ordinal: 1)
      cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: cap.capability_id, role_id: @ic_role.role_id)
      expectation = create(:framework_behavioural_expectation,
        capability_id: cap.capability_id, level_ordinal: 1, description: "Asks good questions")
      @capability = cap
      create(:framework_role_illustration,
        expectation_id: expectation.expectation_id, role_id: @ic_role.role_id,
        description: "Pairs with a senior on framing the problem")
    end
  end

  context "GET /frameworks" do
    should "render the index page with frameworks" do
      sign_in @user
      get frameworks_path

      assert_response :success
      assert_includes response.body, "Engineering Growth"
      assert_includes response.body, "Frameworks"
    end

    should "redirect unauthenticated users to sign in" do
      get frameworks_path

      assert_redirected_to new_user_session_path
    end
  end

  context "GET /frameworks/:id" do
    should "render the show page for a valid framework" do
      sign_in @user
      get framework_path(@framework.framework_id)

      assert_response :success
      assert_includes response.body, "Engineering Growth"
      assert_includes response.body, "turbo-frame"
    end

    should "render with role params filtering" do
      sign_in @user
      get framework_path(@framework.framework_id, roles: [ @ic_role.role_id ])

      assert_response :success
      assert_includes response.body, "Critical Thinking"
    end

    should "redirect to index for an invalid framework_id" do
      sign_in @user
      get framework_path("nonexistent-id")

      assert_redirected_to frameworks_path
    end

    should "redirect unauthenticated users to sign in" do
      get framework_path(@framework.framework_id)

      assert_redirected_to new_user_session_path
    end
  end

  context "while a rebuild holds the framework's stream and its graph is missing" do
    setup do
      @rebuilt_id = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        handler = Frameworks::CommandHandler.new
        handler.create_framework(@rebuilt_id, "Product Growth")
        handler.add_role_family(@rebuilt_id, SecureRandom.uuid_v7, "Product")
        FrameworkExplorerGraph.where(framework_id: @rebuilt_id).delete_all
      end
      @stream = EventStreamNaming.framework_stream(@rebuilt_id, tenant: @tenant)
      sign_in @user
    end

    should "still serve the page" do
      while_rebuilding_stream(@stream) { get framework_path(@rebuilt_id) }

      assert_response :success
      assert_includes response.body, "Product Growth"
    end

    should "still serve the matrix" do
      while_rebuilding_stream(@stream) { get matrix_framework_path(@rebuilt_id) }

      assert_response :success
    end
  end

  context "GET /frameworks/:id/matrix" do
    should "render Turbo Frame without layout" do
      sign_in @user
      get matrix_framework_path(@framework.framework_id, roles: [ @ic_role.role_id ])

      assert_response :success
      assert_includes response.body, "turbo-frame"
      assert_not_includes response.body, "<html"
    end

    should "filter by track" do
      sign_in @user
      get matrix_framework_path(@framework.framework_id, track: "management")

      assert_response :success
      # Management role has no bindings, so no capabilities shown
      assert_includes response.body, "turbo-frame"
    end

    should "render empty state with no matching roles" do
      sign_in @user
      get matrix_framework_path(@framework.framework_id, roles: [ "nonexistent" ])

      assert_response :success
      assert_includes response.body, "Select roles"
    end

    should "redirect unauthenticated users to sign in" do
      get matrix_framework_path(@framework.framework_id)

      assert_redirected_to new_user_session_path
    end
  end

  context "view vs edit mode — pending-suggestion visual indicators" do
    setup do
      # Seed a pending edit on the capability so the decoration concern has
      # something to render. Admin user so /edit is accessible.
      @admin_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        admin_person = create(:person, tenant: @tenant, email: @admin_user.email)
        create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin, person: admin_person)
        cap = FrameworkState::Capability.first
        create(:framework_suggested_edit,
               tenant: @tenant,
               framework_id: @framework.framework_id,
               target_entity_type: "capability",
               target_entity_id: cap.capability_id,
               field: "name",
               current_value: cap.name,
               suggested_value: "Renamed",
               author_id: admin_person.id,
               status: "pending")
      end
    end

    should "not render the wavy pending-edit underline in view mode" do
      sign_in @admin_user
      get framework_path(@framework.framework_id)

      assert_response :success
      assert_not_includes response.body, "decoration-wavy",
        "view mode should not leak pending-edit decorations into the grid"
    end

    should "render the wavy pending-edit underline in edit mode" do
      sign_in @admin_user
      get edit_framework_path(@framework.framework_id)

      assert_response :success
      assert_includes response.body, "decoration-wavy",
        "edit mode should surface pending-edit decorations"
    end
  end

  context "GET /frameworks/:id/edit" do
    should "redirect viewer (no collaborator role) with not-authorised flash" do
      sign_in @user
      get edit_framework_path(@framework.framework_id)

      assert_response :redirect
      assert_match(/not authorized/i, flash[:alert])
    end

    should "render 200 for a collaborator with suggest rights" do
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant, email: @user.email)
        TenantUser.find_by(user: @user).update!(person: person)
        create(:framework_collaborator, tenant: @tenant,
               framework_id: @framework.framework_id, person_id: person.id,
               role: "collaborator")
      end

      sign_in @user
      get edit_framework_path(@framework.framework_id)

      assert_response :success
      assert_includes response.body, "Engineering Growth"
    end

    should "render 200 for a tenant admin" do
      admin_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: admin_user, role: :admin)
      end

      sign_in admin_user
      get edit_framework_path(@framework.framework_id)

      assert_response :success
    end
  end

  context "GET /frameworks/:id/edit/matrix" do
    should "redirect non-collaborator" do
      sign_in @user
      get edit_matrix_framework_path(@framework.framework_id)

      assert_response :redirect
    end

    should "render turbo frame for a collaborator with suggest rights" do
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant, email: @user.email)
        TenantUser.find_by(user: @user).update!(person: person)
        create(:framework_collaborator, tenant: @tenant,
               framework_id: @framework.framework_id, person_id: person.id,
               role: "collaborator")
      end

      sign_in @user
      get edit_matrix_framework_path(@framework.framework_id)

      assert_response :success
      assert_includes response.body, "turbo-frame"
      assert_not_includes response.body, "<html"
    end

    # The grid's kebabs are delegated to ONE root-mounted controller (#380):
    # the frame ships bare triggers carrying ids, never a rendered menu and
    # never a per-kebab Stimulus mount. These are the perf claims that quietly
    # regress the moment someone renders a menu into the matrix again.
    should "ship no menu markup and no per-kebab controller mounts" do
      as_collaborator
      get edit_matrix_framework_path(@framework.framework_id)

      assert_response :success
      assert_includes response.body, %(data-action="explorer-menu#toggle")
      assert_not_includes response.body, %(controller="dropdown")
      assert_not_includes response.body, %(role="menu")
      assert_not_includes response.body, %(role="menuitem")
      assert_not_includes response.body, "reorder-move"
      assert_not_includes response.body, "suggestion-action"
      # Icons are sprite references, not path definitions (the sprite itself is
      # rendered once in the layout, outside this frame).
      assert_includes response.body, %(<use href="#icon-kebab")
      assert_not_includes response.body, "<path"
    end

    should "give every hover control one cluster scope and mark the coarse-pointer fallback" do
      as_collaborator
      get edit_matrix_framework_path(@framework.framework_id)

      assert_response :success
      # The entity owns the scope; every control in its cluster names the same
      # one, so the whole cluster reveals together (HoverCluster).
      assert_includes response.body, %(data-hover-cluster="row")
      assert_includes response.body, %(data-hover-cluster="cell")
      assert_includes response.body, %(data-cluster="row kebab")
      assert_includes response.body, %(data-cluster="cell inline")
      # The old per-control tokens are gone.
      assert_not_includes response.body, "group/ine"
      assert_not_includes response.body, "group/cell"
    end
  end

  context "GET /frameworks/:id/matrix (view mode)" do
    should "ship no hover-cluster machinery — there is nothing to reveal" do
      sign_in @user
      get matrix_framework_path(@framework.framework_id)

      assert_response :success
      assert_not_includes response.body, "data-hover-cluster"
      assert_not_includes response.body, "data-cluster"
      assert_not_includes response.body, "explorer-menu#toggle"
    end
  end

  context "GET /frameworks/:id/expanded_rows/:capability_id" do
    should "render the loaded expanded row for a tenant member" do
      sign_in @user
      get expanded_row_framework_path(@framework.framework_id, capability_id: @capability.capability_id)

      assert_response :success
      assert_not_includes response.body, "<html"
      assert_includes response.body, "Pairs with a senior on framing the problem"
      assert_includes response.body, %(data-loaded="true")
      assert_includes response.body, %(data-capability-id="#{@capability.capability_id}")
      # View mode: no edit affordances in the loaded row.
      assert_not_includes response.body, "Add example"
    end

    should "scope the illustrations to the requested roles" do
      sign_in @user
      get expanded_row_framework_path(@framework.framework_id, capability_id: @capability.capability_id,
                                      roles: [ @mgmt_role.role_id ])

      assert_response :success
      assert_not_includes response.body, "Pairs with a senior on framing the problem"
    end

    should "404 for a capability outside the framework" do
      sign_in @user
      get expanded_row_framework_path(@framework.framework_id, capability_id: SecureRandom.uuid_v7)

      assert_response :not_found
    end

    should "redirect unauthenticated users to sign in" do
      get expanded_row_framework_path(@framework.framework_id, capability_id: @capability.capability_id)

      assert_redirected_to new_user_session_path
    end
  end

  context "GET /frameworks/:id/edit/expanded_rows/:capability_id" do
    should "redirect non-collaborator" do
      sign_in @user
      get edit_expanded_row_framework_path(@framework.framework_id, capability_id: @capability.capability_id)

      assert_response :redirect
    end

    should "render the edit-mode row with its affordances for a collaborator" do
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant, email: @user.email)
        TenantUser.find_by(user: @user).update!(person: person)
        create(:framework_collaborator, tenant: @tenant,
               framework_id: @framework.framework_id, person_id: person.id,
               role: "collaborator")
      end

      sign_in @user
      get edit_expanded_row_framework_path(@framework.framework_id, capability_id: @capability.capability_id)

      assert_response :success
      assert_includes response.body, "Pairs with a senior on framing the problem"
      assert_includes response.body, "Add example"
      assert_includes response.body, "data-editor-action"
    end
  end

  context "live streams" do
    should "join no framework stream in view mode, even for an editor" do
      make_collaborator("editor")
      sign_in @user
      get framework_path(@framework.framework_id)

      assert_empty stream_channels
    end

    should "join the editors' stream in edit mode, but not the publishers', for a collaborator" do
      make_collaborator("collaborator")
      sign_in @user
      get edit_framework_path(@framework.framework_id)

      assert_equal [ Live::FrameworkActivityChannel.name, Live::FrameworkEditorsChannel.name ], stream_channels
    end

    should "join all three streams in edit mode for an editor" do
      make_collaborator("editor")
      sign_in @user
      get edit_framework_path(@framework.framework_id)

      assert_equal [ Live::FrameworkActivityChannel, Live::FrameworkEditorsChannel, Live::FrameworkPublishersChannel ].map(&:name),
        stream_channels
    end
  end

  private

  # Gives @user a Person + a suggest-rights collaborator record, which is what
  # the edit surfaces gate on.
  def as_collaborator
    ActsAsTenant.with_tenant(@tenant) do
      person = create(:person, tenant: @tenant, email: @user.email)
      TenantUser.find_by(user: @user).update!(person: person)
      create(:framework_collaborator, tenant: @tenant,
             framework_id: @framework.framework_id, person_id: person.id,
             role: "collaborator")
    end
    sign_in @user
  end

  def sign_in(user)
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end

  def make_collaborator(role)
    ActsAsTenant.with_tenant(@tenant) do
      person = create(:person, tenant: @tenant, email: @user.email)
      TenantUser.find_by(user: @user).update!(person:)
      create(:framework_collaborator, tenant: @tenant, framework_id: @framework.framework_id, person_id: person.id, role:)
    end
  end

  def stream_channels
    Nokogiri::HTML(response.body).css("turbo-cable-stream-source").map { |source| source["channel"] } -
      [ Live::NotificationsChannel.name ]
  end
end
