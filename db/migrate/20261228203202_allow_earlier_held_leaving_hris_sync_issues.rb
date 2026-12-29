# frozen_string_literal: true

# A leaving_date_held issue may hold a leaving earlier than the HRIS's date:
# inside a withdrawn return's time back, the Org Graph keeps the leaving that
# withdrew it. Only the two dates' clause changes, from `<` to `<>`.
#
# Rolling back fails while any row holds an earlier date; delete those rows first.
class AllowEarlierHeldLeavingHrisSyncIssues < ActiveRecord::Migration[8.1]
  NAME = "hris_sync_issues_names_what_its_kind_needs"

  # @param connection [ActiveRecord::ConnectionAdapters::AbstractAdapter]
  # @return [Boolean] whether the check takes an earlier held date, for tests that step it back
  def self.applied?(connection)
    connection.check_constraints(:hris_sync_issues).find { it.name == NAME }&.expression.to_s.include?("<>")
  end

  def up = replace_check("<>")

  def down = replace_check("<")

  private

  def replace_check(dates)
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'leaving_date_held' THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL
        AND hris_left_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_left_on #{dates} held_left_on
      WHEN hris_left_on IS NOT NULL OR held_left_on IS NOT NULL THEN false
      WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
  end
end
