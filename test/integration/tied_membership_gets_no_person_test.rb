# frozen_string_literal: true

require "test_helper"
require_relative "../support/slack_fixture"

class TiedMembershipGetsNoPersonTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include SlackFixture

  setup do
    build_slack_fixture
    @admin_user = create(:user, password: "password123")
    @moved = create(:user, email: "fresh-address@example.com", password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                           person: create(:person, tenant: @tenant, email: @admin_user.email))
      @leaver = create(:person, tenant: @tenant, status: "inactive")
      @tied = create(:tenant_user, tenant: @tenant, user: @moved, person: nil, slack_user_id: "U_MOVED")
    end
    @tied.update_columns(tied_person_id: @leaver.id)
  end

  should "give the membership no person and link nothing" do
    assert_no_difference -> { Person.unscoped.count } do
      assert_nil @tied.ensure_person!
    end

    assert_nil @tied.reload.person_id
    assert_not @moved.admitted_to?(@tenant)
  end

  should "link a membership tied to someone admitted to them, once its login's address finds them" do
    ActsAsTenant.with_tenant(@tenant) { @leaver.update_columns(status: "active", email: @moved.email) }

    assert_equal @leaver, @tied.ensure_person!
    assert_equal @leaver.id, @tied.reload.person_id
  end

  should "give a membership tied to someone admitted no person while its login's address finds no one else" do
    ActsAsTenant.with_tenant(@tenant) { @leaver.update_columns(status: "active") }

    assert_no_difference -> { Person.unscoped.count } do
      assert_nil @tied.ensure_person!
    end
    assert_nil @tied.reload.person_id
    assert @moved.admitted_to?(@tenant)
  end

  should "return the person a link gave it since the row was loaded, rather than refuse it" do
    stale = TenantUser.find(@tied.id)
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    ActsAsTenant.with_tenant(@tenant) { TenantUser.find(@tied.id).link_to!(chosen, match: :admin) }

    assert_equal chosen, stale.ensure_person!
    assert_not stale.refused_for_tie?
  end

  should "let an admin link it to a person they choose, which admits it" do
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @moved.email) }

    ActsAsTenant.with_tenant(@tenant) { @tied.link_to!(chosen, match: :admin) }

    assert_equal chosen.id, @tied.reload.person_id
    assert @moved.admitted_to?(@tenant)
  end

  should "be linked and admitted once a person carrying its login's address is provisioned" do
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @moved.email) }

    assert_equal @moved.id, chosen.ensure_user!&.id
    assert_equal chosen.id, @tied.reload.person_id
    assert @moved.admitted_to?(@tenant)
  end

  should "refuse a member who is not an admin the link and its candidates" do
    member = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: member, person: create(:person, tenant: @tenant)) }
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    sign_in member

    post link_tenant_user_path(@tied), params: { person_ids: [ chosen.id ] }
    assert_equal "You are not authorized to perform this action.", flash[:alert]
    get link_candidates_tenant_user_path(@tied), params: { q: chosen.name }
    assert_not_includes response.body, chosen.name

    assert_nil @tied.reload.person_id
  end

  context "an admin on the tenant users screens" do
    setup { sign_in @admin_user }

    should "show its page, saying why it has no person and offering a link, with no person made" do
      assert_no_difference -> { Person.unscoped.count } do
        get tenant_user_path(@tied)
      end

      assert_response :success
      assert_includes response.body, @moved.email
      assert_includes response.body, "stood for someone who has left"
      assert_select "form[action=?]", link_tenant_user_path(@tied)
      assert_select "button[disabled]", text: "Promote to admin"
      assert_nil @tied.reload.person_id
    end

    should "link it to a person they choose, which admits it, then show that person" do
      chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, name: "Chosen Person") }

      post link_tenant_user_path(@tied), params: { person_ids: [ chosen.id ] }

      assert_redirected_to tenant_user_path(@tied)
      assert_equal "Account linked.", flash[:notice]
      assert_equal chosen.id, @tied.reload.person_id
      assert @moved.admitted_to?(@tenant)
      follow_redirect!
      assert_select "h1, h2", text: "Chosen Person"
    end

    should "refuse a link to no one, or to more than one person" do
      people = ActsAsTenant.with_tenant(@tenant) { create_list(:person, 2, tenant: @tenant) }

      [ {}, { person_ids: people.map(&:id) } ].each do |params|
        post link_tenant_user_path(@tied), params: params
        assert_equal "Choose one person to link this account to.", flash[:alert]
      end
      assert_nil @tied.reload.person_id
    end

    should "offer only people admitted here with no account and no other account tied to them" do
      ActsAsTenant.with_tenant(@tenant) do
        @free = create(:person, tenant: @tenant, name: "Pick Free")
        create(:person, tenant: @tenant, name: "Pick Gone", status: "inactive")
        create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant, name: "Pick Linked"))
        tied = create(:person, tenant: @tenant, name: "Pick Tied")
        create(:tenant_user, tenant: @tenant, person: nil).update_columns(tied_person_id: tied.id)
      end

      get link_candidates_tenant_user_path(@tied), params: { q: "Pick" }

      assert_response :success
      assert_includes response.body, "Pick Free"
      [ "Pick Gone", "Pick Linked", "Pick Tied" ].each { assert_not_includes response.body, it }
    end

    should "offer no link for a membership tied to someone forgotten" do
      @leaver.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      get tenant_user_path(@tied)

      assert_response :success
      assert_includes response.body, "stood for someone who was forgotten"
      assert_select "form[action=?]", link_tenant_user_path(@tied), count: 0
    end

    should "be refused a promotion" do
      patch tenant_user_path(@tied), params: { tenant_user: { role: "admin" } }

      assert_redirected_to tenant_users_path
      assert_equal TenantUser::NO_ONE_HERE, flash[:alert]
      assert @tied.reload.member?
      assert_nil @tied.person_id
    end

    should "let an admin role be taken back, from a button that is enabled" do
      @tied.update_columns(role: "admin")

      get tenant_user_path(@tied)
      assert_select "button:not([disabled])", text: "Demote to member"

      patch tenant_user_path(@tied), params: { tenant_user: { role: "member" } }

      assert_redirected_to tenant_user_path(@tied)
      assert @tied.reload.member?
      assert_nil @tied.person_id
    end

    should "be refused adding or removing a collaborator role" do
      post tenant_user_collaborators_path(@tied), params: { collaborator: { framework_id: SecureRandom.uuid_v7, role: "editor" } }
      assert_redirected_to tenant_users_path

      delete tenant_user_collaborator_path(@tied, "#{SecureRandom.uuid_v7}:editor::")
      assert_redirected_to tenant_users_path

      assert_nil @tied.reload.person_id
    end

    context "for a membership tied to someone still here" do
      setup { ActsAsTenant.with_tenant(@tenant) { @leaver.update_columns(status: "active") } }

      should "show its page with its role and no framework data, linking nothing" do
        get tenant_user_path(@tied)

        assert_response :success
        assert_select "h1, h2", text: TenantUser.derive_person_name(@moved.email)
        assert_includes response.body, @moved.email
        assert_includes response.body, "Promote to admin"
        assert_includes response.body, ERB::Util.html_escape(TenantUser::NO_PERSON_TIED)
        assert_not_includes response.body, "Add a framework collaborator role"
        assert_nil @tied.reload.person_id
      end

      should "change its role, and take an admin role back" do
        patch tenant_user_path(@tied), params: { tenant_user: { role: "admin" } }
        assert_redirected_to tenant_user_path(@tied)
        assert @tied.reload.admin?

        patch tenant_user_path(@tied), params: { tenant_user: { role: "member" } }
        assert @tied.reload.member?
        assert_nil @tied.person_id
      end

      should "refuse adding or removing a collaborator role, saying the same" do
        post tenant_user_collaborators_path(@tied), params: { collaborator: { framework_id: SecureRandom.uuid_v7, role: "editor" } }
        assert_equal TenantUser::NO_PERSON_TIED, flash[:alert]

        delete tenant_user_collaborator_path(@tied, "#{SecureRandom.uuid_v7}:editor::")
        assert_equal TenantUser::NO_PERSON_TIED, flash[:alert]

        assert_nil @tied.reload.person_id
      end

      should "refuse a collaborator role with the leaver's reason when its login's address names someone who has left" do
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @moved.email, status: "inactive") }

        post tenant_user_collaborators_path(@tied), params: { collaborator: { framework_id: SecureRandom.uuid_v7, role: "editor" } }

        assert_equal TenantUser::LEFT_ADDRESS, flash[:alert]
        assert_nil @tied.reload.person_id
      end
    end
  end

  should "gain no person when its login signs in" do
    sign_in @moved

    get root_path

    assert_nil @tied.reload.person_id
  end

  should "act as no one in Slack" do
    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_MOVED", client: SlackFixture::FakeClient.new(emails: { "U_MOVED" => @moved.email }))

    assert_not identity.member?
    assert_nil @tied.reload.person_id
  end
end
