# frozen_string_literal: true

require "test_helper"

# An admin removes an account with no person (#1031): the grants stream
# records its role and grants removed, by whom, and the row ends, kept.
class AccountGrants::RemoveAccountTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin_person = create(:person, tenant: @tenant)
      @admin = create(:tenant_user, tenant: @tenant, person: @admin_person, role: :admin)
      @leaver = create(:person, tenant: @tenant, status: "inactive")
      @login = create(:user, email: "moved@example.com")
      @account = create(:tenant_user, tenant: @tenant, user: @login, person: nil, role: :admin)
      AccountGrants::CommandHandler.new.add(:org_graph_editor, @account)
    end
    @account.update_columns(tied_person_id: @leaver.id)
  end

  def remove!(account = @account, removed_by_id: @admin_person.id)
    ActsAsTenant.with_tenant(@tenant) { PersonlessMemberships.new(@tenant).remove!(account, removed_by_id:) }
  end

  def grants = ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.load_grants }

  def last(type) = Rails.configuration.event_store.read.of_type(type).to_a.last

  should "record its role and grants removed, naming who removed them" do
    remove!

    assert_nil grants.role_of(@account.id)
    assert_not grants.holds?(:org_graph_editor, @account.id)
    assert_equal [ @account.id, @admin_person.id ],
                 last(AccountGrants::Events::AccountRoleRemoved).data.values_at(:tenant_user_id, :removed_by_id)
    assert_equal [ @account.id, @admin_person.id ],
                 last(AccountGrants::Events::OrgGraphEditorRemoved).data.values_at(:tenant_user_id, :removed_by_id)
  end

  should "end the row, keeping it, so the login can't sign in here" do
    assert_equal [ @login.id ], remove!

    row = TenantUser.unscoped.find(@account.id)
    assert_not_nil row.forgotten_at
    assert_nil row.user_id
    assert_not @login.reload.admitted_to?(@tenant)
    assert_equal "moved@example.com", @login.email
  end

  should "end its MCP access and notifications here" do
    client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    token = Mcp::AccessToken.create!(application: client, resource_owner_id: @login.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
    event = Noticed::Event.create!(type: "FeedbackReceivedNotifier", record: @admin_person, params: { tenant_id: @tenant.id })
    Noticed::Notification.create!(type: "FeedbackReceivedNotifier::Notification", event:, recipient: @login)

    remove!

    assert_predicate token.reload, :revoked?
    assert_not Noticed::Notification.where(recipient: @login).exists?
  end

  should "refuse the last admitted admin, ending nothing" do
    @account.update_columns(tied_person_id: nil)
    @admin.update_columns(role: "member")

    assert_raises(AccountGrants::Aggregate::LastAdmin) { remove! }
    assert_predicate @account.reload, :admin?
    assert grants.holds?(:org_graph_editor, @account.id)
  end

  should "refuse an account with a person" do
    assert_raises(AccountGrants::Aggregate::AccountGone) { remove!(@admin) }
    assert_nil @admin.reload.forgotten_at
  end

  should "refuse an account that has ended" do
    remove!

    assert_raises(AccountGrants::Aggregate::AccountGone) { remove!(TenantUser.unscoped.find(@account.id)) }
  end

  should "remove an account whose stream link names someone since destroyed" do
    ended = ActsAsTenant.with_tenant(@tenant) do
      gone = create(:person, tenant: @tenant)
      account = create(:tenant_user, tenant: @tenant, person: nil)
      account.link_to!(gone, match: :admin)
      account.update_columns(person_id: nil, tied_person_id: gone.id)
      gone.destroy!
      account
    end

    remove!(ended)

    assert_not_nil TenantUser.unscoped.find(ended.id).forgotten_at
    assert_nil grants.person_of(ended.id)
  end
end
