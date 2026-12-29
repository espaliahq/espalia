# frozen_string_literal: true

require "test_helper"

class Operations::System::GlobalAdminChangesTest < ActiveSupport::TestCase
  setup do
    @admin = create(:user, global_admin: true)
  end

  def context(user) = AuthorizationContext.new(user:, tenant_user: nil, person: nil)
  def list(user = @admin, **params) = Operations::System::GlobalAdminChanges.call(context: context(user), params:)

  should "refuse an account that is not a global admin, a tenant admin included" do
    tenant = create(:tenant)
    member = create(:user)
    tenant_admin = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user: member, role: :admin) }

    assert_raises(Pundit::NotAuthorizedError) do
      Operations::System::GlobalAdminChanges.call(
        context: AuthorizationContext.new(user: member, tenant_user: tenant_admin, person: nil), params: {}
      )
    end
  end

  should "list each change newest first, with the account, the value, the source and the time" do
    other = create(:user)
    travel 1.minute
    other.update!(global_admin: true, global_admin_source: "console")
    travel 1.minute
    other.update!(global_admin: false, global_admin_source: "console")

    changes = list[:changes].select { [ @admin.id, other.id ].include?(it.dig(:account, :id)) }

    assert_equal [ [ other.email, false, "console" ], [ other.email, true, "console" ], [ @admin.email, true, "seed" ] ],
                 changes.map { [ it.dig(:account, :email), it[:global_admin], it[:source] ] }
    assert_equal GlobalAdminChange.where(user_id: other.id).order(:created_at).last.created_at.iso8601, changes.first[:changed_at]
  end

  should "say an account is gone and keep its id" do
    gone = create(:user, global_admin: true)
    gone_id = gone.id
    gone.destroy!

    row = list[:changes].find { it.dig(:account, :id) == gone_id }

    assert_equal({ id: gone_id, email: nil, deleted: true }, row[:account])
  end

  should "page fifty at a time and return the last page for one past it" do
    create_list(:user, Operations::System::GlobalAdminChanges::PAGE_SIZE, global_admin: true)
    total = GlobalAdminChange.count
    pages = total.fdiv(50).ceil

    first = list
    assert_equal [ 1, pages, total ], first.values_at(:page, :pages, :total)
    assert_equal 50, first[:changes].size
    assert_equal [ pages, total - ((pages - 1) * 50) ], list(page: pages + 7).then { [ it[:page], it[:changes].size ] }
  end
end
