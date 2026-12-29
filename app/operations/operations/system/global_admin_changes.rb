# frozen_string_literal: true

# Who was made a global admin or stopped being one, when, and where the change
# came from ([#618](https://github.com/espaliahq/espalia/issues/618)). Read by
# the Global admin audit page and the `system_global_admin_changes` tool, for
# global admins only ({GlobalAdminChangePolicy}).
#
# A row names its account by id. The account's email comes from the `users`
# row; a deleted account has none, so the row says so and keeps the id.
class Operations::System::GlobalAdminChanges < Operations::Base
  PAGE_SIZE = 50

  description "List changes to global admin, newest first: the account, whether it became or stopped being a " \
              "global admin, where the change came from, and when. #{PAGE_SIZE} a page. Global admins only."
  category :read
  approval :none

  parameter :page, Integer

  def policy_check
    authorize GlobalAdminChange, :index?
  end

  # @return [Hash] `{ changes: [{ id, account: { id, email|nil, deleted }, global_admin, source, changed_at }],
  #   page:, pages:, total: }`. A page past the last returns the last.
  def perform
    total = newest_first.count
    pages = [ total.fdiv(PAGE_SIZE).ceil, 1 ].max
    page = params[:page].to_i.clamp(1, pages)
    rows = newest_first.offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE).to_a
    emails = User.where(id: rows.map(&:user_id)).pluck(:id, :email).to_h

    { changes: rows.map { payload(it, emails[it.user_id]) }, page:, pages:, total: }
  end

  private

  def newest_first = GlobalAdminChange.order(created_at: :desc, id: :desc)

  def payload(row, email)
    {
      id: row.id,
      account: { id: row.user_id, email:, deleted: email.nil? },
      global_admin: row.global_admin,
      source: row.source,
      changed_at: row.created_at.iso8601
    }
  end
end
