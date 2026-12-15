# frozen_string_literal: true

class AddRefusedFieldToHrisSyncIssues < ActiveRecord::Migration[8.1]
  def change
    add_column :hris_sync_issues, :setting, :string
    add_column :hris_sync_issues, :field_id, :string
    add_column :hris_sync_issues, :field_label, :string
    add_index :hris_sync_issues, %i[tenant_id setting], unique: true, where: "kind = 'refused_field'",
                                                        name: "index_hris_sync_issues_one_refused_field_per_setting"
  end
end
