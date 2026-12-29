# frozen_string_literal: true

require "test_helper"

class Tenant::UsersControllerTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    @admin_user  = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @admin_tu  = create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      @member_tu = create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
    end
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    context "GET /tenant/users" do
      should "render the tenant user index" do
        get tenant_users_path
        assert_response :success
        assert_includes response.body, "Tenant users"
        assert_includes response.body, @admin_user.email
        assert_includes response.body, @member_user.email
      end

      should "tell the viewer they are the only admin while another member has a person" do
        ActsAsTenant.with_tenant(@tenant) { @member_tu.update!(person: create(:person, tenant: @tenant)) }

        get tenant_users_path

        assert_select "[data-sole-admin]", text: /You're the only admin of this organisation/
      end

      should "not tell the viewer they are the only admin when the other member has no person" do
        get tenant_users_path

        assert_select "[data-sole-admin]", count: 0
      end

      should "not tell the viewer they are the only admin once a second admin exists" do
        ActsAsTenant.with_tenant(@tenant) do
          @member_tu.update!(person: create(:person, tenant: @tenant))
          create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
        end

        get tenant_users_path

        assert_select "[data-sole-admin]", count: 0
      end
    end

    context "GET /tenant/users/:id" do
      should "render the user detail page" do
        ActsAsTenant.with_tenant(@tenant) { @member_tu.link_to!(create(:person, tenant: @tenant, email: @member_user.email), match: :admin) }

        get tenant_user_path(@member_tu)
        assert_response :success
        assert_includes response.body, @member_user.email
        assert_includes response.body, "Tenant role"
        assert_includes response.body, "Framework involvement"
      end

      should "create and link nobody for an account whose email matches no person" do
        assert_no_page_writes { get tenant_user_path(@member_tu) }

        assert_response :success
        assert_includes response.body, "This account has no person here yet"
        assert_select "button", text: "Link account"
        assert_select "button", text: "Remove account"
        assert_nil @member_tu.reload.person_id
      end

      should "link nobody for an account whose email names a person here" do
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @member_user.email, name: "Same Address") }

        assert_no_page_writes { get tenant_user_path(@member_tu) }

        assert_select "button", text: "Link account"
        assert_not_includes response.body, "Same Address"
        assert_nil @member_tu.reload.person_id
      end

      should "show the account with no person when its person is held by another account" do
        ActsAsTenant.with_tenant(@tenant) do
          held = create(:person, tenant: @tenant, email: @member_user.email, name: "Held Elsewhere")
          create(:tenant_user, tenant: @tenant, person: nil).link_to!(held, match: :admin)
        end

        assert_no_page_writes { get tenant_user_path(@member_tu) }

        assert_response :success
        assert_select "button", text: "Link account"
        assert_select "button", text: "Remove account"
        assert_not_includes response.body, "Held Elsewhere"
        assert_nil @member_tu.reload.person_id
      end

      should "show the account with no person when its email names someone who has left" do
        ActsAsTenant.with_tenant(@tenant) do
          create(:person, tenant: @tenant, email: @member_user.email, name: "Gone Already", status: "inactive")
        end

        assert_no_page_writes { get tenant_user_path(@member_tu) }

        assert_response :success
        assert_includes response.body, "signs in with has left, so it can&#39;t sign in here"
        assert_select "button[disabled]", text: "Promote to admin"
        assert_includes response.body, "Link this account to a person here to make it an admin."
        assert_select "button", text: "Remove account"
        assert_not_includes response.body, "Gone Already"
        assert_nil @member_tu.reload.person_id
      end

      should "keep Demote live for an admin account whose email names someone who has left" do
        ActsAsTenant.with_tenant(@tenant) do
          create(:person, tenant: @tenant, email: @member_user.email, status: "inactive")
          @member_tu.update_columns(role: "admin")
        end

        get tenant_user_path(@member_tu)

        assert_select "button:not([disabled])", text: "Demote to member"
      end

      should "offer only removal for an account tied for good" do
        ActsAsTenant.with_tenant(@tenant) do
          forgotten = create(:person, tenant: @tenant)
          forgotten.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
          @member_tu.update_columns(tied_person_id: forgotten.id)
        end

        get tenant_user_path(@member_tu)

        assert_response :success
        assert_includes response.body, "stood for someone who was forgotten"
        assert_select "button", text: "Link account", count: 0
        assert_select "button", text: "Remove account"
      end
    end

    context "PATCH /tenant/users/:id" do
      should "promote a member to admin" do
        patch tenant_user_path(@member_tu),
              params: { tenant_user: { role: "admin" } }
        assert_redirected_to tenant_user_path(@member_tu)
        assert_equal "admin", @member_tu.reload.role
      end

      should "demote an admin when another admin exists" do
        ActsAsTenant.with_tenant(@tenant) do
          create(:tenant_user, tenant: @tenant, user: create(:user), role: :admin)
        end
        patch tenant_user_path(@admin_tu),
              params: { tenant_user: { role: "member" } }
        assert_redirected_to tenant_user_path(@admin_tu)
        assert_equal "member", @admin_tu.reload.role
      end

      should "reject an unknown role without raising" do
        patch tenant_user_path(@member_tu),
              params: { tenant_user: { role: "supervisor" } }
        assert_redirected_to tenant_user_path(@member_tu)
        follow_redirect!
        assert_includes response.body, "Invalid tenant role"
        assert_equal "member", @member_tu.reload.role
      end

      should "refuse to demote the last admin" do
        patch tenant_user_path(@admin_tu),
              params: { tenant_user: { role: "member" } }
        assert_redirected_to tenant_user_path(@admin_tu)
        follow_redirect!
        assert_includes response.body, "last tenant administrator"
        assert_equal "admin", @admin_tu.reload.role
      end

      should "count only admins who haven't left, and still list and change a leaver's row" do
        leaver = ActsAsTenant.with_tenant(@tenant) do
          create(:tenant_user, tenant: @tenant, user: create(:user), role: :admin,
                               person: create(:person, tenant: @tenant, status: "inactive"))
        end

        get tenant_users_path
        assert_includes response.body, leaver.user.email

        patch tenant_user_path(@admin_tu), params: { tenant_user: { role: "member" } }
        follow_redirect!
        assert_includes response.body, "last tenant administrator"
        assert_equal "admin", @admin_tu.reload.role

        patch tenant_user_path(leaver), params: { tenant_user: { role: "member" } }
        assert_redirected_to tenant_user_path(leaver)
        assert_equal "member", leaver.reload.role
      end

      should "keep a leaver admin's role changeable when no admitted admin remains" do
        @member_user.update!(global_admin: true, global_admin_source: "console")
        delete destroy_user_session_path
        sign_in @member_user
        ActsAsTenant.with_tenant(@tenant) { @admin_tu.ensure_person!.update!(status: "inactive") }

        get tenant_user_path(@admin_tu)

        assert_response :success
        assert_not_includes response.body, "last tenant administrator"
        assert_select "button[type=submit]:not([disabled])", text: "Demote to member"
      end

      should "refuse when the person holds two accounts, rather than change the wrong one" do
        person = @member_tu.ensure_person!
        ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: create(:user), person:) }

        patch tenant_user_path(@member_tu), params: { tenant_user: { role: "admin" } }

        assert_redirected_to tenant_user_path(@member_tu)
        follow_redirect!
        assert_includes response.body, "more than one account"
        assert_equal "member", @member_tu.reload.role
      end
    end
    context "PATCH /tenant/users/:id for an account whose email names someone who has left" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          create(:person, tenant: @tenant, email: @member_user.email, status: "inactive")
        end
      end

      should "demote it, leaving it with no person" do
        @member_tu.update_columns(role: "admin")

        patch tenant_user_path(@member_tu), params: { tenant_user: { role: "member" } }

        assert_redirected_to tenant_user_path(@member_tu)
        assert_equal "Tenant role updated.", flash[:notice]
        assert_predicate @member_tu.reload, :member?
        assert_nil @member_tu.person_id
      end

      should "refuse to promote it" do
        patch tenant_user_path(@member_tu), params: { tenant_user: { role: "admin" } }

        assert_redirected_to tenant_user_path(@member_tu)
        assert_equal "Link this account to a person here to make it an admin.", flash[:alert]
        assert_predicate @member_tu.reload, :member?
      end
    end

    context "GET then DELETE /tenant/users/:id for an account nobody has signed in to" do
      should "remove it, as opening its page gave it no person" do
        get tenant_user_path(@member_tu)
        delete tenant_user_path(@member_tu)

        assert_redirected_to tenant_users_path
        assert_equal "Account removed.", flash[:notice]
        assert_not TenantUser.exists?(@member_tu.id)
      end
    end

    context "DELETE /tenant/users/:id" do
      should "remove an account with no person and say so" do
        personless = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil) }

        delete tenant_user_path(personless)

        assert_redirected_to tenant_users_path
        assert_equal "Account removed.", flash[:notice]
        assert_not TenantUser.exists?(personless.id)
      end

      should "refuse an account with a person, saying why" do
        @member_tu.ensure_person!

        delete tenant_user_path(@member_tu)

        assert_redirected_to tenant_user_path(@member_tu)
        assert_match "could not be removed", flash[:alert]
        assert TenantUser.exists?(@member_tu.id)
      end
    end
  end

  context "once the account signs in" do
    should "give it its person, though an admin opened its page first" do
      sign_in @admin_user
      get tenant_user_path(@member_tu)
      assert_nil @member_tu.reload.person_id

      reset!
      sign_in @member_user
      get root_path

      assert_equal @member_user.email, @member_tu.reload.person&.email
    end
  end

  context "as a tenant member" do
    setup { sign_in @member_user }

    should "deny GET /tenant/users" do
      get tenant_users_path
      assert_redirected_to root_path
    end

    should "deny GET /tenant/users/:id" do
      get tenant_user_path(@admin_tu)
      assert_redirected_to root_path
    end

    should "deny PATCH /tenant/users/:id" do
      patch tenant_user_path(@admin_tu),
            params: { tenant_user: { role: "member" } }
      assert_redirected_to root_path
      assert_equal "admin", @admin_tu.reload.role
    end

    should "deny DELETE /tenant/users/:id" do
      personless = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil) }

      delete tenant_user_path(personless)

      assert_redirected_to root_path
      assert TenantUser.exists?(personless.id)
    end
  end

  context "unauthenticated" do
    should "redirect to sign in" do
      get tenant_users_path
      assert_redirected_to new_user_session_path
    end
  end

  private

  def sign_in(user)
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end

  private

  def assert_no_page_writes(&)
    ActsAsTenant.with_tenant(@tenant) { @admin_tu.ensure_person! }
    assert_no_difference([ -> { Person.unscoped.where(tenant: @tenant).count }, -> { Rails.configuration.event_store.read.count } ], &)
  end
end
