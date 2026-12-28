# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_28_175851) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "assessment_cycle_enrollments", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "concluded_at"
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.datetime "enrolled_at", null: false
    t.uuid "level_id"
    t.integer "level_ordinal"
    t.uuid "person_id", null: false
    t.uuid "role_id"
    t.string "status", default: "enrolled", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.string "withdrawal_reason"
    t.datetime "withdrawn_at"
    t.index ["cycle_id", "person_id"], name: "idx_assessment_cycle_enrollments_unique", unique: true
    t.index ["tenant_id", "person_id", "status"], name: "idx_assessment_cycle_enrollments_by_person_status"
    t.index ["tenant_id"], name: "index_assessment_cycle_enrollments_on_tenant_id"
  end

  create_table "assessment_cycle_progress", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "aligned_at"
    t.uuid "aligned_by_id"
    t.integer "aligned_framework_version"
    t.datetime "alignment_started_at"
    t.uuid "alignment_started_by_id"
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.uuid "home_level_id"
    t.uuid "home_role_id"
    t.uuid "joined_level_id"
    t.uuid "joined_role_id"
    t.datetime "manager_completed_at"
    t.uuid "person_id", null: false
    t.datetime "self_completed_at"
    t.datetime "started_at"
    t.string "status", default: "in_progress", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["aligned_by_id"], name: "idx_assessment_cycle_progress_aligned_by_id", where: "(aligned_by_id IS NOT NULL)"
    t.index ["alignment_started_by_id"], name: "idx_assessment_cycle_progress_alignment_started_by_id", where: "(alignment_started_by_id IS NOT NULL)"
    t.index ["cycle_id", "person_id"], name: "idx_assessment_cycle_progress_unique", unique: true
    t.index ["tenant_id", "person_id", "status"], name: "idx_assessment_cycle_progress_by_person_status"
    t.index ["tenant_id"], name: "index_assessment_cycle_progress_on_tenant_id"
  end

  create_table "assessment_cycle_role_alignments", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "aligned_at"
    t.uuid "aligned_by_id"
    t.integer "aligned_framework_version"
    t.datetime "alignment_started_at", null: false
    t.uuid "alignment_started_by_id"
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.uuid "framework_id", null: false
    t.boolean "home", default: false, null: false
    t.integer "level_ordinal"
    t.uuid "person_id", null: false
    t.datetime "reopened_at"
    t.uuid "reopened_by_id"
    t.uuid "role_id", null: false
    t.string "status", default: "aligning", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.boolean "whole_assessment", default: false, null: false
    t.index ["cycle_id", "person_id", "role_id"], name: "idx_assessment_cycle_role_alignments_unique", unique: true
    t.index ["tenant_id", "person_id"], name: "idx_assessment_cycle_role_alignments_by_person"
    t.index ["tenant_id"], name: "index_assessment_cycle_role_alignments_on_tenant_id"
  end

  create_table "assessment_cycles", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.string "cycle_type", null: false
    t.uuid "defined_by"
    t.uuid "framework_id", null: false
    t.integer "framework_version", null: false
    t.integer "latest_framework_version", null: false
    t.string "name", null: false
    t.datetime "opened_at", null: false
    t.date "planned_end_at"
    t.string "status", default: "open", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "cycle_id"], name: "idx_assessment_cycles_unique_cycle_id", unique: true
    t.index ["tenant_id", "framework_id"], name: "idx_assessment_cycles_by_framework"
    t.index ["tenant_id", "framework_id"], name: "idx_assessment_cycles_one_open_per_framework", unique: true, where: "((status)::text = 'open'::text)"
    t.index ["tenant_id"], name: "index_assessment_cycles_on_tenant_id"
  end

  create_table "assessment_explorations", id: :uuid, default: nil, force: :cascade do |t|
    t.text "close_note"
    t.datetime "closed_at"
    t.uuid "closed_by_id"
    t.datetime "created_at", null: false
    t.uuid "framework_id", null: false
    t.string "outcome"
    t.uuid "person_id", null: false
    t.text "start_note"
    t.datetime "started_at", null: false
    t.uuid "started_by_id"
    t.string "status", default: "open", null: false
    t.uuid "target_level_id", null: false
    t.integer "target_level_ordinal"
    t.uuid "target_role_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["person_id", "framework_id", "target_role_id"], name: "idx_assessment_explorations_one_open_per_role", unique: true, where: "((status)::text = 'open'::text)"
    t.index ["person_id", "framework_id"], name: "idx_assessment_explorations_by_person"
    t.index ["tenant_id"], name: "index_assessment_explorations_on_tenant_id"
  end

  create_table "assessment_level_ratings", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "aligned_by_id"
    t.text "aligned_comment"
    t.string "aligned_frequency"
    t.uuid "capability_stable_id", null: false
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.uuid "framework_id", null: false
    t.datetime "last_aligned_at"
    t.datetime "last_manager_rated_at"
    t.datetime "last_self_rated_at"
    t.integer "level_ordinal", null: false
    t.uuid "manager_rated_by_id"
    t.text "manager_rated_comment"
    t.string "manager_rated_frequency"
    t.uuid "manager_rated_via_role_id"
    t.string "manager_rating_source"
    t.string "migration_status", default: "not_flagged", null: false
    t.uuid "person_id", null: false
    t.text "reassessment_reason"
    t.uuid "seeded_from_cycle_id"
    t.text "self_rated_comment"
    t.string "self_rated_frequency"
    t.uuid "self_rated_via_role_id"
    t.string "self_rating_source"
    t.string "source", default: "human", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["cycle_id", "person_id", "framework_id", "capability_stable_id", "level_ordinal"], name: "idx_assessment_ratings_cycle_person_cap_level", unique: true
    t.index ["cycle_id", "person_id"], name: "idx_assessment_ratings_cycle_person"
    t.index ["person_id", "framework_id"], name: "index_assessment_level_ratings_on_person_id_and_framework_id"
    t.index ["seeded_from_cycle_id"], name: "idx_assessment_ratings_seeded_from_cycle_id", where: "(seeded_from_cycle_id IS NOT NULL)"
    t.index ["tenant_id"], name: "index_assessment_level_ratings_on_tenant_id"
  end

  create_table "budget_lines", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.date "starts_on", null: false
    t.date "ends_on", null: false
    t.decimal "amount", precision: 14, scale: 2
    t.string "currency"
    t.string "period"
    t.decimal "head_count", precision: 8, scale: 2
    t.uuid "role_id"
    t.uuid "level_id"
    t.string "role_name"
    t.string "level_name"
    t.string "location", default: "", null: false
    t.string "cost_centre", default: "", null: false
    t.string "origin", null: false
    t.date "approved_on"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "updated_by_person_id"
    t.index ["tenant_id"], name: "index_budget_lines_on_tenant_id"
    t.index ["updated_by_person_id"], name: "index_budget_lines_on_updated_by_person_id"
    t.check_constraint "amount IS NOT NULL OR head_count IS NOT NULL", name: "budget_lines_amount_or_head_count"
    t.check_constraint "amount IS NULL OR amount >= 0::numeric AND currency IS NOT NULL AND period IS NOT NULL", name: "budget_lines_amount_has_currency"
    t.check_constraint "head_count IS NULL OR head_count > 0::numeric", name: "budget_lines_head_count_positive"
    t.check_constraint "starts_on <= ends_on", name: "budget_lines_period_ordered"
  end

  create_table "calibration_session_members", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "added_by"
    t.datetime "created_at", null: false
    t.string "member_type", null: false
    t.uuid "person_id", null: false
    t.uuid "session_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["person_id"], name: "index_calibration_session_members_on_person_id"
    t.index ["session_id", "member_type"], name: "idx_on_session_id_member_type_9b43d58e4d"
    t.index ["session_id", "person_id"], name: "index_calibration_session_members_on_session_id_and_person_id", unique: true
    t.index ["tenant_id"], name: "index_calibration_session_members_on_tenant_id"
  end

  create_table "calibration_sessions", id: :uuid, default: nil, force: :cascade do |t|
    t.string "close_reason"
    t.datetime "closed_at"
    t.uuid "closed_by_id"
    t.datetime "created_at", null: false
    t.uuid "cycle_id", null: false
    t.uuid "defined_by"
    t.uuid "facilitator_id", null: false
    t.uuid "framework_id", null: false
    t.integer "framework_version"
    t.string "name", null: false
    t.datetime "started_at"
    t.uuid "started_by_id"
    t.string "status", default: "draft", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.datetime "archived_at"
    t.uuid "archived_by_id"
    t.index ["facilitator_id"], name: "index_calibration_sessions_on_facilitator_id"
    t.index ["status"], name: "index_calibration_sessions_on_status"
    t.index ["tenant_id", "cycle_id"], name: "index_calibration_sessions_on_tenant_id_and_cycle_id"
    t.index ["tenant_id"], name: "index_calibration_sessions_on_tenant_id"
  end

  create_table "event_store_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.binary "data", null: false
    t.uuid "event_id", null: false
    t.string "event_type", null: false
    t.binary "metadata"
    t.datetime "valid_at"
    t.index ["created_at"], name: "index_event_store_events_on_created_at"
    t.index ["event_id"], name: "index_event_store_events_on_event_id", unique: true
    t.index ["event_type"], name: "index_event_store_events_on_event_type"
    t.index ["valid_at"], name: "index_event_store_events_on_valid_at"
  end

  create_table "event_store_events_in_streams", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "event_id", null: false
    t.integer "position"
    t.string "stream", null: false
    t.index ["created_at"], name: "index_event_store_events_in_streams_on_created_at"
    t.index ["event_id"], name: "index_event_store_events_in_streams_on_event_id"
    t.index ["stream", "event_id"], name: "index_event_store_events_in_streams_on_stream_and_event_id", unique: true
    t.index ["stream", "position"], name: "index_event_store_events_in_streams_on_stream_and_position", unique: true
  end

  create_table "evidence_items", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "author_id", null: false
    t.uuid "capability_stable_id"
    t.text "content", null: false
    t.datetime "created_at", null: false
    t.string "custom_type_label"
    t.uuid "cycle_id"
    t.datetime "edited_at"
    t.uuid "edited_by_id"
    t.string "evidence_type", null: false
    t.jsonb "external_reference", default: {}, null: false
    t.string "feedback_direction"
    t.uuid "framework_id", null: false
    t.integer "level_ordinal"
    t.string "link_status", default: "active", null: false
    t.uuid "person_id", null: false
    t.datetime "recorded_at", null: false
    t.string "source", null: false
    t.uuid "tenant_id", null: false
    t.string "title"
    t.datetime "updated_at", null: false
    t.text "withdrawal_reason"
    t.datetime "withdrawn_at"
    t.uuid "withdrawn_by_id"
    t.boolean "recorded_unplaced", default: false, null: false
    t.string "recorded_via"
    t.index ["author_id"], name: "index_evidence_items_on_author_id"
    t.index ["edited_by_id"], name: "idx_evidence_items_edited_by_id", where: "(edited_by_id IS NOT NULL)"
    t.index ["person_id", "framework_id", "capability_stable_id", "level_ordinal"], name: "idx_evidence_items_anchor"
    t.index ["tenant_id", "cycle_id", "person_id"], name: "idx_evidence_items_tenant_cycle_person"
    t.index ["tenant_id", "person_id", "link_status"], name: "idx_evidence_items_tenant_person_status"
    t.index ["tenant_id", "updated_at", "id"], name: "idx_evidence_items_feed"
    t.index ["tenant_id"], name: "index_evidence_items_on_tenant_id"
    t.index ["withdrawn_by_id"], name: "idx_evidence_items_withdrawn_by_id", where: "(withdrawn_by_id IS NOT NULL)"
  end

  create_table "evidence_links", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "capability_stable_id", null: false
    t.datetime "created_at", null: false
    t.uuid "evidence_id", null: false
    t.uuid "framework_id", null: false
    t.integer "level_ordinal", null: false
    t.string "link_status", default: "active", null: false
    t.datetime "linked_at", null: false
    t.uuid "linked_by_id"
    t.uuid "person_id", null: false
    t.text "removal_reason"
    t.datetime "removed_at"
    t.uuid "removed_by_id"
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.string "valence"
    t.index ["evidence_id", "capability_stable_id", "level_ordinal"], name: "idx_evidence_links_natural_key", unique: true
    t.index ["evidence_id"], name: "index_evidence_links_on_evidence_id"
    t.index ["person_id", "framework_id", "capability_stable_id", "level_ordinal", "link_status"], name: "idx_evidence_links_anchor"
    t.index ["tenant_id"], name: "index_evidence_links_on_tenant_id"
  end

  create_table "evidence_placement_suggestions", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "evidence_id", null: false
    t.uuid "person_id", null: false
    t.uuid "framework_id", null: false
    t.uuid "capability_stable_id", null: false
    t.integer "level_ordinal", null: false
    t.string "valence", null: false
    t.decimal "confidence", precision: 3, scale: 2, null: false
    t.text "rationale"
    t.string "status", default: "pending", null: false
    t.uuid "decided_by_id"
    t.datetime "decided_at"
    t.text "dismiss_reason"
    t.string "model", null: false
    t.string "prompt_version", null: false
    t.datetime "generated_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "provider", null: false
    t.index ["evidence_id", "capability_stable_id", "level_ordinal"], name: "idx_evidence_placement_suggestions_cell", unique: true
    t.index ["person_id", "framework_id", "status"], name: "idx_evidence_placement_suggestions_person"
    t.index ["tenant_id"], name: "index_evidence_placement_suggestions_on_tenant_id"
  end

  create_table "evidence_requests", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "cancelled_at"
    t.uuid "capability_stable_id", null: false
    t.datetime "created_at", null: false
    t.uuid "cycle_id"
    t.text "decline_reason"
    t.datetime "declined_at"
    t.datetime "due_at"
    t.datetime "due_soon_reminded_at"
    t.uuid "evidence_id"
    t.uuid "framework_id", null: false
    t.datetime "last_reminded_at"
    t.integer "level_ordinal", null: false
    t.text "message"
    t.datetime "no_response_reminded_at"
    t.uuid "person_id", null: false
    t.jsonb "reminder_history", default: [], null: false
    t.datetime "requested_at", null: false
    t.uuid "requested_by_id", null: false
    t.uuid "requestee_person_id", null: false
    t.datetime "responded_at"
    t.string "status", default: "pending", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["person_id", "framework_id"], name: "index_evidence_requests_on_person_id_and_framework_id"
    t.index ["requested_by_id"], name: "index_evidence_requests_on_requested_by_id"
    t.index ["requestee_person_id"], name: "index_evidence_requests_on_requestee_person_id"
    t.index ["status", "requested_at"], name: "index_evidence_requests_on_status_and_requested_at"
    t.index ["status"], name: "index_evidence_requests_on_status"
    t.index ["tenant_id", "cycle_id", "person_id"], name: "idx_evidence_requests_tenant_cycle_person"
    t.index ["tenant_id"], name: "index_evidence_requests_on_tenant_id"
  end

  create_table "exchange_rates", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "from_currency", null: false
    t.string "to_currency", null: false
    t.decimal "rate", precision: 24, scale: 12, null: false
    t.date "applies_from", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "updated_by_person_id"
    t.index "tenant_id, LEAST(from_currency, to_currency), GREATEST(from_currency, to_currency), applies_from", name: "index_exchange_rates_on_pair_and_date", unique: true
    t.index ["updated_by_person_id"], name: "index_exchange_rates_on_updated_by_person_id"
    t.check_constraint "from_currency::text <> to_currency::text", name: "exchange_rates_two_currencies"
    t.check_constraint "rate > 0::numeric", name: "exchange_rates_positive"
  end

  create_table "feedback_drafts", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "token", null: false
    t.string "author_email", null: false
    t.uuid "recipient_person_id"
    t.uuid "assignment_id"
    t.text "content", null: false
    t.string "evidence_type", null: false
    t.jsonb "external_reference", default: {}, null: false
    t.string "source", default: "slack", null: false
    t.datetime "expires_at", null: false
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id"], name: "index_feedback_drafts_on_tenant_id"
    t.index ["token"], name: "index_feedback_drafts_on_token", unique: true
  end

  create_table "feedback_exchange_acks", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "evidence_id", null: false
    t.string "consumer", null: false
    t.string "remote_id", null: false
    t.string "remote_url"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "evidence_id", "consumer"], name: "idx_feedback_exchange_acks_item_consumer", unique: true
  end

  create_table "feedback_exchange_imports", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "origin", null: false
    t.string "external_id", null: false
    t.uuid "evidence_id"
    t.uuid "recipient_id"
    t.string "status", null: false
    t.string "skip_reason"
    t.jsonb "record"
    t.datetime "peer_updated_at"
    t.datetime "synced_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "origin", "external_id"], name: "index_feedback_exchange_imports_on_origin_key", unique: true
    t.index ["tenant_id", "recipient_id"], name: "index_feedback_exchange_imports_on_skipped_recipient", where: "((status)::text = 'skipped'::text)"
    t.index ["tenant_id", "status", "skip_reason"], name: "index_feedback_exchange_imports_on_status"
  end

  create_table "framework_behavioural_expectations", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "capability_id", null: false
    t.datetime "created_at", null: false
    t.text "description", null: false
    t.uuid "expectation_id", null: false
    t.integer "level_ordinal", null: false
    t.uuid "stable_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "capability_id", "level_ordinal"], name: "idx_fw_behav_expectations_on_tenant_cap_level", unique: true
    t.index ["tenant_id", "expectation_id"], name: "idx_fw_behav_expectations_on_tenant_and_expectation", unique: true
    t.index ["tenant_id"], name: "index_framework_behavioural_expectations_on_tenant_id"
  end

  create_table "framework_capabilities", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "capability_id", null: false
    t.uuid "category_id", null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "name", null: false
    t.integer "ordinal"
    t.uuid "stable_id", null: false
    t.string "status", default: "active", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "capability_id"], name: "index_framework_capabilities_on_tenant_id_and_capability_id", unique: true
    t.index ["tenant_id", "stable_id"], name: "index_framework_capabilities_on_tenant_id_and_stable_id"
    t.index ["tenant_id"], name: "index_framework_capabilities_on_tenant_id"
  end

  create_table "framework_capability_categories", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "category_id", null: false
    t.datetime "created_at", null: false
    t.decimal "deficit_threshold", precision: 5, scale: 2
    t.text "description"
    t.uuid "framework_id", null: false
    t.string "name", null: false
    t.integer "ordinal"
    t.integer "overperformance_cap"
    t.string "status", default: "active", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "category_id"], name: "idx_fw_cap_categories_on_tenant_and_category", unique: true
    t.index ["tenant_id"], name: "index_framework_capability_categories_on_tenant_id"
  end

  create_table "framework_capability_role_bindings", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "binding_id", null: false
    t.uuid "capability_id", null: false
    t.datetime "created_at", null: false
    t.decimal "deficit_threshold", precision: 5, scale: 2
    t.integer "overperformance_cap"
    t.uuid "role_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.decimal "weight", precision: 5, scale: 2, default: "1.0", null: false
    t.index ["tenant_id", "binding_id"], name: "idx_fw_cap_role_bindings_on_tenant_and_binding", unique: true
    t.index ["tenant_id", "capability_id", "role_id"], name: "idx_fw_cap_role_bindings_on_tenant_cap_role", unique: true
    t.index ["tenant_id"], name: "index_framework_capability_role_bindings_on_tenant_id"
  end

  create_table "framework_collaborators", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "framework_id", null: false
    t.uuid "person_id", null: false
    t.string "role", null: false
    t.uuid "scope_id"
    t.string "scope_type"
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["framework_id", "person_id", "role", "scope_type", "scope_id"], name: "idx_framework_collaborators_scoped_unique", unique: true, where: "((scope_type IS NOT NULL) AND (scope_id IS NOT NULL))"
    t.index ["framework_id", "person_id", "role"], name: "idx_framework_collaborators_unscoped_unique", unique: true, where: "((scope_type IS NULL) AND (scope_id IS NULL))"
    t.index ["framework_id", "person_id"], name: "index_framework_collaborators_on_framework_id_and_person_id"
    t.index ["person_id"], name: "index_framework_collaborators_on_person_id"
    t.index ["tenant_id"], name: "index_framework_collaborators_on_tenant_id"
    t.check_constraint "(scope_type IS NULL) = (scope_id IS NULL)", name: "chk_framework_collaborators_scope_consistency"
  end

  create_table "framework_explorer_graphs", primary_key: "framework_id", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "format_version", default: 1, null: false
    t.jsonb "graph_data", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.uuid "last_event_id"
    t.index ["tenant_id"], name: "index_framework_explorer_graphs_on_tenant_id"
  end

  create_table "framework_levels", id: :uuid, default: nil, force: :cascade do |t|
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.boolean "is_entry", default: false, null: false
    t.uuid "level_id", null: false
    t.integer "ordinal", null: false
    t.uuid "role_id", null: false
    t.uuid "tenant_id", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "level_id"], name: "index_framework_levels_on_tenant_id_and_level_id", unique: true
    t.index ["tenant_id", "role_id", "ordinal"], name: "index_framework_levels_on_tenant_id_and_role_id_and_ordinal", unique: true
    t.index ["tenant_id"], name: "index_framework_levels_on_tenant_id"
  end

  create_table "framework_migration_mappings", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "framework_id", null: false
    t.uuid "from_stable_id"
    t.uuid "mapping_id", null: false
    t.string "mapping_type", null: false
    t.integer "published_version", null: false
    t.string "reason"
    t.boolean "requires_reassessment", default: false, null: false
    t.uuid "tenant_id", null: false
    t.uuid "to_stable_id"
    t.datetime "updated_at", null: false
    t.index ["framework_id", "published_version"], name: "idx_on_framework_id_published_version_db5c09f0b2"
    t.index ["mapping_id"], name: "index_framework_migration_mappings_on_mapping_id", unique: true
    t.index ["tenant_id"], name: "index_framework_migration_mappings_on_tenant_id"
  end

  create_table "framework_publications", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "draft_version", null: false
    t.text "error_message"
    t.datetime "finished_at"
    t.uuid "framework_id", null: false
    t.string "job_id"
    t.integer "published_version"
    t.uuid "requested_by_id", null: false
    t.datetime "started_at"
    t.integer "status", default: 0, null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["framework_id", "created_at"], name: "index_framework_publications_on_framework_id_and_created_at"
    t.index ["framework_id"], name: "idx_framework_publications_one_in_flight", unique: true, where: "(finished_at IS NULL)"
    t.index ["requested_by_id"], name: "index_framework_publications_on_requested_by_id"
    t.index ["tenant_id"], name: "index_framework_publications_on_tenant_id"
  end

  create_table "framework_role_families", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "department"
    t.text "description"
    t.uuid "framework_id", null: false
    t.string "name", null: false
    t.uuid "role_family_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "framework_id"], name: "index_framework_role_families_on_tenant_id_and_framework_id"
    t.index ["tenant_id", "role_family_id"], name: "index_framework_role_families_on_tenant_id_and_role_family_id", unique: true
    t.index ["tenant_id"], name: "index_framework_role_families_on_tenant_id"
  end

  create_table "framework_role_illustrations", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "description", null: false
    t.uuid "expectation_id", null: false
    t.uuid "illustration_id", null: false
    t.integer "ordinal", null: false
    t.uuid "role_id", null: false
    t.uuid "stable_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "expectation_id", "role_id"], name: "idx_fw_role_illustrations_on_tenant_exp_role"
    t.index ["tenant_id", "illustration_id"], name: "idx_fw_role_illustrations_on_tenant_and_illustration", unique: true
    t.index ["tenant_id"], name: "index_framework_role_illustrations_on_tenant_id"
  end

  create_table "framework_roles", id: :uuid, default: nil, force: :cascade do |t|
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.uuid "role_family_id", null: false
    t.uuid "role_id", null: false
    t.uuid "tenant_id", null: false
    t.string "track", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "role_id"], name: "index_framework_roles_on_tenant_id_and_role_id", unique: true
    t.index ["tenant_id"], name: "index_framework_roles_on_tenant_id"
  end

  create_table "framework_states", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "current_published_version", default: 0, null: false
    t.decimal "deficit_threshold", precision: 5, scale: 2
    t.boolean "draft_in_progress", default: false, null: false
    t.integer "draft_version"
    t.uuid "framework_id", null: false
    t.decimal "mastery_threshold", precision: 5, scale: 2
    t.decimal "meeting_expectation_threshold", precision: 5, scale: 2
    t.string "name", null: false
    t.integer "overperformance_cap", default: 1, null: false
    t.uuid "tenant_id", null: false
    t.decimal "underperforming_threshold", precision: 5, scale: 2
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "framework_id"], name: "index_framework_states_on_tenant_id_and_framework_id", unique: true
    t.index ["tenant_id"], name: "index_framework_states_on_tenant_id"
  end

  create_table "framework_suggested_edits", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "author_id", null: false
    t.datetime "created_at", null: false
    t.text "current_value"
    t.string "field"
    t.uuid "framework_id", null: false
    t.string "kind", default: "edit", null: false
    t.uuid "parent_id"
    t.jsonb "proposed_attributes", default: {}, null: false
    t.text "rationale"
    t.uuid "resulting_suggestion_id"
    t.datetime "reviewed_at"
    t.uuid "reviewed_by"
    t.text "reviewer_comment"
    t.string "status", default: "pending", null: false
    t.text "suggested_value"
    t.uuid "suggestion_id", null: false
    t.uuid "target_entity_id"
    t.string "target_entity_type", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["framework_id", "kind", "status"], name: "index_fw_suggested_edits_on_kind"
    t.index ["framework_id", "status"], name: "index_framework_suggested_edits_on_framework_id_and_status"
    t.index ["suggestion_id"], name: "index_framework_suggested_edits_on_suggestion_id", unique: true
    t.index ["target_entity_type", "target_entity_id", "field"], name: "index_fw_suggested_edits_on_target"
    t.index ["tenant_id"], name: "index_framework_suggested_edits_on_tenant_id"
  end

  create_table "framework_suggestion_comments", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "author_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.datetime "deleted_at"
    t.uuid "deleted_by_id"
    t.text "deletion_reason"
    t.datetime "edited_at"
    t.uuid "edited_by_id"
    t.uuid "framework_id", null: false
    t.uuid "parent_id"
    t.datetime "posted_at", null: false
    t.string "status", default: "active", null: false
    t.uuid "suggestion_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["framework_id", "status"], name: "idx_fw_suggestion_comments_framework"
    t.index ["parent_id"], name: "idx_fw_suggestion_comments_parent", where: "(parent_id IS NOT NULL)"
    t.index ["suggestion_id", "status"], name: "idx_fw_suggestion_comments_thread"
    t.index ["tenant_id"], name: "index_framework_suggestion_comments_on_tenant_id"
  end

  create_table "global_admin_changes", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "user_id", null: false
    t.boolean "global_admin", null: false
    t.string "source", null: false
    t.datetime "created_at", null: false
    t.index ["user_id"], name: "index_global_admin_changes_on_user_id"
    t.check_constraint "source::text = ANY (ARRAY['admin_task'::character varying, 'seed'::character varying, 'console'::character varying, 'baseline'::character varying]::text[])", name: "global_admin_changes_source"
  end

  create_table "hris_leavings_confirmations", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "hold_id", null: false
    t.string "provider", null: false
    t.jsonb "counts", null: false
    t.string "people_digest", null: false
    t.date "hold_first_seen_on", null: false
    t.uuid "confirmed_by_user_id", null: false
    t.datetime "confirmed_at", null: false
    t.string "outcome", default: "pending", null: false
    t.jsonb "attempts", default: [], null: false
    t.datetime "settled_at"
    t.jsonb "settled_counts"
    t.string "settled_correlation_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "confirmed_as_platform_admin", default: false, null: false
    t.string "void_reason"
    t.string "connection_digest"
    t.index ["tenant_id"], name: "index_hris_leavings_confirmations_on_tenant_id"
    t.index ["tenant_id"], name: "index_hris_leavings_confirmations_one_pending_per_tenant", unique: true, where: "((outcome)::text = 'pending'::text)"
    t.check_constraint "(outcome::text = 'pending'::text) = (settled_at IS NULL)", name: "hris_leavings_confirmations_settled_unless_pending"
    t.check_constraint "outcome::text <> 'applied'::text OR settled_correlation_id IS NOT NULL AND settled_counts IS NOT NULL", name: "hris_leavings_confirmations_applied_names_its_run"
    t.check_constraint "outcome::text = ANY (ARRAY['pending'::character varying, 'applied'::character varying, 'attempted'::character varying, 'voided'::character varying]::text[])", name: "hris_leavings_confirmations_outcome"
    t.check_constraint "void_reason IS NULL OR outcome::text = 'voided'::text AND (void_reason::text = ANY (ARRAY['hold_changed'::character varying, 'operator'::character varying, 'below_brake'::character varying]::text[]))", name: "hris_leavings_confirmations_void_reason"
  end

  create_table "hris_sync_issues", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "provider", null: false
    t.string "kind", null: false
    t.uuid "unit_id"
    t.uuid "parent_id"
    t.uuid "structure_unit_id"
    t.date "first_seen_on", null: false
    t.date "last_seen_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "user_id"
    t.uuid "person_id"
    t.string "setting"
    t.string "field_id"
    t.string "field_label"
    t.jsonb "counts"
    t.datetime "notified_at"
    t.date "hris_left_on"
    t.date "held_left_on"
    t.uuid "notified_user_id"
    t.uuid "notice_event_id"
    t.date "hris_returned_on"
    t.index ["notice_event_id"], name: "index_hris_sync_issues_on_notice_event_id", where: "(notice_event_id IS NOT NULL)"
    t.index ["tenant_id", "kind", "unit_id"], name: "index_hris_sync_issues_on_tenant_id_and_kind_and_unit_id", unique: true
    t.index ["tenant_id", "kind", "user_id"], name: "index_hris_sync_issues_on_tenant_id_and_kind_and_user_id", unique: true, where: "(user_id IS NOT NULL)"
    t.index ["tenant_id", "person_id"], name: "index_hris_sync_issues_one_leaving_date_held_per_person", unique: true, where: "((kind)::text = 'leaving_date_held'::text)"
    t.index ["tenant_id", "person_id"], name: "index_hris_sync_issues_one_leaving_unwritten_per_person", unique: true, where: "((kind)::text = 'leaving_unwritten'::text)"
    t.index ["tenant_id", "person_id"], name: "index_hris_sync_issues_one_return_held_per_person", unique: true, where: "((kind)::text = 'return_held'::text)"
    t.index ["tenant_id", "setting"], name: "index_hris_sync_issues_one_refused_field_per_setting", unique: true, where: "((kind)::text = 'refused_field'::text)"
    t.index ["tenant_id"], name: "index_hris_sync_issues_on_tenant_id"
    t.index ["tenant_id"], name: "index_hris_sync_issues_one_leavings_held_per_tenant", unique: true, where: "((kind)::text = 'leavings_held'::text)"
    t.index ["tenant_id"], name: "index_hris_sync_issues_one_no_admin_per_tenant", unique: true, where: "((kind)::text = 'no_admin'::text)"
    t.index ["tenant_id"], name: "index_hris_sync_issues_one_one_admin_per_tenant", unique: true, where: "((kind)::text = 'one_admin'::text)"
    t.check_constraint "\nCASE\n    WHEN kind::text = 'leaving_date_held'::text THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL AND hris_left_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_left_on < held_left_on AND hris_returned_on IS NULL\n    WHEN kind::text = 'return_held'::text THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL AND hris_left_on IS NULL AND hris_returned_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_returned_on < held_left_on\n    WHEN hris_left_on IS NOT NULL OR held_left_on IS NOT NULL OR hris_returned_on IS NOT NULL THEN false\n    WHEN kind::text = 'no_admin'::text THEN unit_id IS NULL AND user_id IS NULL\n    WHEN kind::text = 'one_admin'::text THEN unit_id IS NULL\n    ELSE (kind::text = 'login_address'::text) = (unit_id IS NULL AND user_id IS NOT NULL)\nEND", name: "hris_sync_issues_names_what_its_kind_needs"
  end

  create_table "hris_unit_parent_proposals", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "unit_id", null: false
    t.uuid "parent_id", null: false
    t.date "first_seen_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "unit_id"], name: "index_hris_unit_parent_proposals_on_tenant_id_and_unit_id", unique: true
    t.index ["tenant_id"], name: "index_hris_unit_parent_proposals_on_tenant_id"
  end

  create_table "level_comparison_groups", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "snapshot_id", null: false
    t.uuid "framework_id", null: false
    t.uuid "role_id", null: false
    t.integer "level_ordinal", null: false
    t.integer "group_size", null: false
    t.jsonb "capability_medians", default: {}, null: false
    t.jsonb "category_medians", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "capability_counts", default: {}, null: false
    t.jsonb "category_counts", default: {}, null: false
    t.index ["snapshot_id", "role_id", "level_ordinal"], name: "idx_on_snapshot_id_role_id_level_ordinal_9db6c1f62a", unique: true
  end

  create_table "level_comparison_snapshots", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.date "taken_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "taken_on"], name: "index_level_comparison_snapshots_on_tenant_id_and_taken_on", unique: true
  end

  create_table "manager_assessment_delegations", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "delegate_person_id", null: false
    t.datetime "expires_at"
    t.uuid "framework_id", null: false
    t.uuid "granted_by_id", null: false
    t.uuid "person_id", null: false
    t.string "reason"
    t.datetime "revoked_at"
    t.uuid "revoked_by_id"
    t.string "status", default: "active", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "delegate_person_id"], name: "idx_manager_assessment_delegations_on_delegate"
    t.index ["tenant_id", "person_id", "framework_id", "delegate_person_id"], name: "idx_manager_assessment_delegations_unique", unique: true
    t.index ["tenant_id"], name: "index_manager_assessment_delegations_on_tenant_id"
  end

  create_table "mcp_pending_approvals", id: :uuid, default: nil, force: :cascade do |t|
    t.jsonb "arguments", default: {}, null: false
    t.uuid "client_application_id", null: false
    t.datetime "created_at", null: false
    t.datetime "executed_at"
    t.datetime "expires_at", null: false
    t.string "operation_class", null: false
    t.jsonb "result_payload"
    t.integer "status", default: 0, null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.uuid "user_id", null: false
    t.index ["client_application_id"], name: "index_mcp_pending_approvals_on_client_application_id"
    t.index ["tenant_id", "status", "expires_at"], name: "idx_on_tenant_id_status_expires_at_7ab622369a"
    t.index ["tenant_id"], name: "index_mcp_pending_approvals_on_tenant_id"
    t.index ["user_id"], name: "idx_mcp_pending_approvals_pending_by_user", where: "(status = 0)"
    t.index ["user_id"], name: "index_mcp_pending_approvals_on_user_id"
  end

  create_table "noticed_events", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "notifications_count"
    t.jsonb "params"
    t.uuid "record_id"
    t.string "record_type"
    t.string "type"
    t.datetime "updated_at", null: false
    t.index ["record_type", "record_id"], name: "index_noticed_events_on_record"
  end

  create_table "noticed_notifications", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "event_id", null: false
    t.datetime "read_at"
    t.uuid "recipient_id", null: false
    t.string "recipient_type", null: false
    t.datetime "seen_at"
    t.string "type"
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_noticed_notifications_on_event_id"
    t.index ["recipient_type", "recipient_id"], name: "index_noticed_notifications_on_recipient"
  end

  create_table "oauth_access_grants", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "application_id", null: false
    t.string "code_challenge"
    t.string "code_challenge_method"
    t.datetime "created_at", null: false
    t.integer "expires_in", null: false
    t.text "redirect_uri", null: false
    t.uuid "resource_owner_id", null: false
    t.datetime "revoked_at"
    t.string "scopes", default: "", null: false
    t.uuid "tenant_id", null: false
    t.string "token", null: false
    t.index ["application_id"], name: "index_oauth_access_grants_on_application_id"
    t.index ["resource_owner_id"], name: "index_oauth_access_grants_on_resource_owner_id"
    t.index ["tenant_id"], name: "index_oauth_access_grants_on_tenant_id"
    t.index ["token"], name: "index_oauth_access_grants_on_token", unique: true
  end

  create_table "oauth_access_tokens", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "application_id", null: false
    t.datetime "created_at", null: false
    t.integer "expires_in"
    t.string "previous_refresh_token", default: "", null: false
    t.string "refresh_token"
    t.uuid "resource_owner_id"
    t.datetime "revoked_at"
    t.string "scopes"
    t.uuid "tenant_id", null: false
    t.string "token", null: false
    t.index ["application_id"], name: "index_oauth_access_tokens_on_application_id"
    t.index ["refresh_token"], name: "index_oauth_access_tokens_on_refresh_token", unique: true
    t.index ["resource_owner_id"], name: "index_oauth_access_tokens_on_resource_owner_id"
    t.index ["tenant_id"], name: "index_oauth_access_tokens_on_tenant_id"
    t.index ["token"], name: "index_oauth_access_tokens_on_token", unique: true
  end

  create_table "oauth_applications", id: :uuid, default: nil, force: :cascade do |t|
    t.boolean "confidential", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "dynamically_registered_at"
    t.string "name", null: false
    t.text "redirect_uri", null: false
    t.string "scopes", default: "", null: false
    t.string "secret", null: false
    t.string "uid", null: false
    t.datetime "updated_at", null: false
    t.index ["dynamically_registered_at"], name: "idx_oauth_applications_dcr_registered", where: "(dynamically_registered_at IS NOT NULL)"
    t.index ["uid"], name: "index_oauth_applications_on_uid", unique: true
  end

  create_table "org_fact_ages", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "person_id", null: false
    t.string "fact", null: false
    t.uuid "unit_id"
    t.jsonb "value"
    t.datetime "changed_at", null: false
    t.datetime "confirmed_at"
    t.datetime "checked_at", null: false
    t.uuid "checked_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "checked_at"], name: "index_org_fact_ages_on_tenant_id_and_checked_at"
    t.index ["tenant_id", "person_id", "fact", "unit_id"], name: "index_org_fact_ages_on_fact", unique: true, nulls_not_distinct: true
  end

  create_table "org_fact_periods", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "subject_type", null: false
    t.uuid "subject_id", null: false
    t.string "fact", null: false
    t.string "key", default: "", null: false
    t.jsonb "value"
    t.string "provider"
    t.date "effective_from", null: false
    t.date "effective_to"
    t.datetime "learned_at", null: false
    t.datetime "superseded_at"
    t.uuid "event_id", null: false
    t.uuid "learned_by_event_id", null: false
    t.uuid "superseded_by_event_id"
    t.index ["tenant_id", "learned_by_event_id"], name: "index_org_fact_periods_on_tenant_id_and_learned_by_event_id"
    t.index ["tenant_id", "subject_type", "fact", "learned_at"], name: "index_org_fact_periods_for_as_of"
    t.index ["tenant_id", "subject_type", "subject_id", "fact", "key", "effective_from"], name: "index_org_fact_periods_on_current_knowledge", unique: true, where: "(superseded_at IS NULL)"
    t.index ["tenant_id", "superseded_by_event_id"], name: "index_org_fact_periods_on_tenant_id_and_superseded_by_event_id"
  end

  create_table "org_fact_providers", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "fact", null: false
    t.string "provider", null: false
    t.date "effective_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "fields", default: {}, null: false
    t.index ["tenant_id", "fact"], name: "index_org_fact_providers_on_tenant_id_and_fact", unique: true
  end

  create_table "org_leavers", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "person_id", null: false
    t.date "left_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "left_on"], name: "index_org_leavers_on_tenant_id_and_left_on"
    t.index ["tenant_id", "person_id"], name: "index_org_leavers_on_tenant_id_and_person_id", unique: true
  end

  create_table "org_memberships", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "unit_id", null: false
    t.uuid "person_id", null: false
    t.float "allocation"
    t.string "role"
    t.string "provider", null: false
    t.date "member_since", null: false
    t.date "effective_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "person_id"], name: "index_org_memberships_on_tenant_id_and_person_id"
    t.index ["tenant_id", "unit_id", "person_id"], name: "index_org_memberships_on_tenant_id_and_unit_id_and_person_id", unique: true
  end

  create_table "org_taxonomy_levels", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "name", null: false
    t.integer "position", null: false
    t.date "effective_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "provider", default: "espalia", null: false
    t.date "provider_effective_on"
    t.string "provider_field"
    t.uuid "parent_level_ids", array: true
    t.boolean "top"
    t.uuid "structure_unit_id"
    t.uuid "copied_from_level_id"
    t.index ["tenant_id", "structure_unit_id", "position"], name: "index_org_taxonomy_levels_on_structure_position", unique: true, nulls_not_distinct: true
  end

  create_table "org_unit_activities", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "unit_id"
    t.uuid "event_id", null: false
    t.string "event_type", null: false
    t.bigint "position", null: false
    t.string "subject"
    t.uuid "person_id"
    t.uuid "other_unit_id"
    t.uuid "actor_id"
    t.string "provider"
    t.jsonb "before"
    t.jsonb "after"
    t.date "effective_on"
    t.datetime "learned_at", null: false
    t.string "causation_id"
    t.string "correlation_id"
    t.uuid "changes_back_id"
    t.uuid "changed_back_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "plan_id"
    t.string "plan_change_id"
    t.string "cause_id"
    t.index ["tenant_id", "cause_id"], name: "index_org_unit_activities_on_tenant_id_and_cause_id"
    t.index ["tenant_id", "event_id", "unit_id"], name: "idx_on_tenant_id_event_id_unit_id_e1d30b18ce", unique: true
    t.index ["tenant_id", "event_id"], name: "index_org_unit_activities_organisation_wide", unique: true, where: "(unit_id IS NULL)"
    t.index ["tenant_id", "unit_id", "cause_id"], name: "idx_on_tenant_id_unit_id_cause_id_edeaf670d0"
    t.index ["tenant_id", "unit_id", "position"], name: "idx_on_tenant_id_unit_id_position_0480dd5559"
    t.index ["tenant_id", "unit_id", "subject", "position"], name: "idx_on_tenant_id_unit_id_subject_position_932e79679d"
  end

  create_table "org_unit_owners", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "unit_id", null: false
    t.uuid "person_id", null: false
    t.date "owner_since", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "person_id"], name: "index_org_unit_owners_on_tenant_id_and_person_id"
    t.index ["tenant_id", "unit_id", "person_id"], name: "index_org_unit_owners_on_tenant_id_and_unit_id_and_person_id", unique: true
  end

  create_table "org_unit_successions", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "succession_id", null: false
    t.uuid "predecessor_id", null: false
    t.uuid "successor_id", null: false
    t.date "effective_on", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "predecessor_id"], name: "index_org_unit_successions_on_tenant_id_and_predecessor_id"
    t.index ["tenant_id", "succession_id", "predecessor_id", "successor_id"], name: "index_org_unit_successions_on_link", unique: true
    t.index ["tenant_id", "successor_id"], name: "index_org_unit_successions_on_tenant_id_and_successor_id"
  end

  create_table "org_units", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "name", null: false
    t.date "name_effective_on", null: false
    t.uuid "parent_id"
    t.date "parent_effective_on", null: false
    t.uuid "level_id", null: false
    t.string "provider", null: false
    t.string "external_ref"
    t.date "created_on", null: false
    t.date "retired_on"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.date "owners_lost_on"
    t.index ["tenant_id", "parent_id"], name: "index_org_units_on_tenant_id_and_parent_id"
    t.index ["tenant_id", "provider", "external_ref"], name: "index_org_units_on_live_external_ref", unique: true, where: "((external_ref IS NOT NULL) AND (retired_on IS NULL))"
  end

  create_table "org_upcoming_leavings", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "person_id", null: false
    t.date "left_on", null: false
    t.date "upcoming_since", null: false
    t.string "provider", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "left_on"], name: "index_org_upcoming_leavings_on_tenant_id_and_left_on"
    t.index ["tenant_id", "person_id"], name: "index_org_upcoming_leavings_on_tenant_id_and_person_id", unique: true
  end

  create_table "pay_bands", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "level_id"
    t.string "role_name", null: false
    t.string "level_name", null: false
    t.string "location", default: "", null: false
    t.string "location_key", default: "", null: false
    t.string "currency", null: false
    t.string "period", null: false
    t.decimal "minimum", precision: 14, scale: 2, null: false
    t.decimal "midpoint", precision: 14, scale: 2, null: false
    t.decimal "maximum", precision: 14, scale: 2, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "role_family_id"
    t.uuid "role_id"
    t.integer "level_ordinal"
    t.integer "position", null: false
    t.uuid "updated_by_person_id"
    t.index ["tenant_id", "position"], name: "index_pay_bands_on_tenant_id_and_position"
    t.index ["tenant_id", "role_family_id", "role_id", "level_ordinal", "level_id", "location_key"], name: "index_pay_bands_one_per_matcher", unique: true, nulls_not_distinct: true
    t.index ["updated_by_person_id"], name: "index_pay_bands_on_updated_by_person_id"
    t.check_constraint "level_ordinal > 0", name: "pay_bands_level_number_positive"
    t.check_constraint "minimum <= midpoint AND midpoint <= maximum", name: "pay_bands_ordered"
    t.check_constraint "minimum >= 0::numeric", name: "pay_bands_not_negative"
    t.check_constraint "role_id IS NULL OR role_family_id IS NULL", name: "pay_bands_role_or_family"
  end

  create_table "people", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "department"
    t.string "email"
    t.string "external_id"
    t.jsonb "hris_raw_data"
    t.string "hris_source"
    t.string "job_title"
    t.string "level_id"
    t.uuid "manager_id"
    t.string "name", null: false
    t.string "role_id"
    t.string "status", default: "active", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.datetime "forgotten_at"
    t.string "forgotten_external_id_digest"
    t.index "tenant_id, lower((email)::text)", name: "index_people_on_tenant_id_and_lower_email", unique: true
    t.index ["manager_id"], name: "index_people_on_manager_id"
    t.index ["tenant_id", "email"], name: "index_people_on_tenant_id_and_email", unique: true
    t.index ["tenant_id", "external_id"], name: "index_people_on_tenant_id_and_external_id", unique: true, where: "(external_id IS NOT NULL)"
    t.index ["tenant_id", "forgotten_external_id_digest"], name: "index_people_on_tenant_id_and_forgotten_external_id_digest", unique: true, where: "(forgotten_external_id_digest IS NOT NULL)"
    t.index ["tenant_id", "status"], name: "index_people_on_tenant_id_and_status"
    t.index ["tenant_id"], name: "index_people_on_tenant_id"
    t.check_constraint "forgotten_at IS NULL AND email IS NOT NULL OR forgotten_at IS NOT NULL AND name::text = 'Former member'::text", name: "people_identified_unless_forgotten"
  end

  create_table "person_development_comments", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "author_id", null: false
    t.text "body", null: false
    t.uuid "capability_stable_id"
    t.string "commentable_type", null: false
    t.datetime "created_at", null: false
    t.datetime "deleted_at"
    t.uuid "deleted_by_id"
    t.text "deletion_reason"
    t.datetime "edited_at"
    t.uuid "edited_by_id"
    t.uuid "evidence_id"
    t.uuid "framework_id", null: false
    t.integer "level_ordinal"
    t.uuid "parent_id"
    t.uuid "person_id", null: false
    t.datetime "posted_at", null: false
    t.string "status", default: "active", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["author_id"], name: "index_person_development_comments_on_author_id"
    t.index ["evidence_id", "capability_stable_id", "level_ordinal"], name: "idx_pdc_evidence_link_anchor", where: "(evidence_id IS NOT NULL)"
    t.index ["parent_id"], name: "idx_pdc_parent", where: "(parent_id IS NOT NULL)"
    t.index ["person_id", "framework_id", "commentable_type", "capability_stable_id", "level_ordinal"], name: "idx_pdc_cell_anchor"
    t.index ["tenant_id", "person_id", "status"], name: "idx_pdc_tenant_person_status"
    t.index ["tenant_id"], name: "index_person_development_comments_on_tenant_id"
  end

  create_table "person_framework_assignments", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "current_cycle_id"
    t.uuid "framework_id", null: false
    t.uuid "level_id", null: false
    t.uuid "person_id", null: false
    t.uuid "role_id", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["person_id", "framework_id"], name: "idx_on_person_id_framework_id_860f7ad292"
    t.index ["tenant_id", "person_id", "framework_id"], name: "idx_person_framework_assignments_unique", unique: true
    t.index ["tenant_id"], name: "index_person_framework_assignments_on_tenant_id"
  end

  create_table "plan_encryption_keys", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.uuid "person_id"
    t.string "cipher", null: false
    t.text "key_material"
    t.datetime "destroyed_at"
    t.string "destroyed_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "person_id"], name: "index_plan_keys_on_person", where: "(person_id IS NOT NULL)"
    t.index ["tenant_id", "plan_id", "person_id"], name: "index_plan_keys_one_per_person_in_plan", unique: true, where: "(person_id IS NOT NULL)"
    t.index ["tenant_id", "plan_id"], name: "index_plan_keys_one_per_plan", unique: true, where: "(person_id IS NULL)"
    t.check_constraint "destroyed_at IS NULL AND key_material IS NOT NULL OR destroyed_at IS NOT NULL AND key_material IS NULL AND destroyed_reason IS NOT NULL", name: "plan_encryption_keys_live_or_destroyed"
  end

  create_table "planning_rule_defaults", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "rule", null: false
    t.jsonb "value", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "updated_by_person_id"
    t.index ["tenant_id", "rule"], name: "index_planning_rule_defaults_on_tenant_id_and_rule", unique: true
    t.index ["updated_by_person_id"], name: "index_planning_rule_defaults_on_updated_by_person_id"
  end

  create_table "projection_versions", primary_key: "name", id: :string, force: :cascade do |t|
    t.datetime "applied_at", null: false
    t.integer "version", null: false
  end

  create_table "recorded_reporting_managers", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "framework_id", null: false
    t.uuid "manager_id", null: false
    t.uuid "person_id", null: false
    t.string "source", default: "hris", null: false
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "person_id", "framework_id"], name: "idx_recorded_reporting_managers_unique", unique: true
    t.index ["tenant_id"], name: "index_recorded_reporting_managers_on_tenant_id"
  end

  create_table "reference_currencies", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "currency", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "updated_by_person_id"
    t.index ["tenant_id"], name: "index_reference_currencies_on_tenant_id", unique: true
    t.index ["updated_by_person_id"], name: "index_reference_currencies_on_updated_by_person_id"
  end

  create_table "team_planning_history_entries", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.uuid "scenario_id", null: false
    t.integer "position", null: false
    t.string "action", null: false
    t.string "subject_id"
    t.string "facet"
    t.string "kind"
    t.jsonb "end_state"
    t.string "sealed_fields", default: [], null: false, array: true
    t.uuid "pinned_from_scenario_id"
    t.uuid "pinned_from_event_id"
    t.uuid "reverses_event_id"
    t.uuid "actor_id"
    t.datetime "at", null: false
    t.uuid "undone_by_id"
    t.datetime "undone_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "note"
    t.uuid "noted_event_id"
    t.jsonb "settles"
    t.index ["scenario_id", "position"], name: "idx_on_scenario_id_position_e9b21b3bad", unique: true
    t.index ["tenant_id", "plan_id"], name: "index_team_planning_history_entries_on_tenant_id_and_plan_id"
  end

  create_table "team_planning_overrides", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.uuid "scenario_id", null: false
    t.string "subject_id", null: false
    t.string "facet", null: false
    t.string "kind", null: false
    t.jsonb "end_state", default: {}, null: false
    t.boolean "pinned", default: false, null: false
    t.uuid "pinned_from_scenario_id"
    t.uuid "pinned_from_event_id"
    t.uuid "event_id", null: false
    t.uuid "set_by_id"
    t.datetime "set_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "note"
    t.index ["scenario_id", "subject_id", "facet"], name: "idx_on_scenario_id_subject_id_facet_ac0f7b0215", unique: true
    t.index ["tenant_id", "plan_id", "scenario_id"], name: "idx_on_tenant_id_plan_id_scenario_id_59115d760f"
  end

  create_table "team_planning_plan_members", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.uuid "person_id", null: false
    t.string "role", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "see_pay", default: false, null: false
    t.uuid "see_pay_granted_by_id"
    t.datetime "see_pay_granted_at"
    t.boolean "see_pay_by_recovery", default: false, null: false
    t.index ["plan_id", "person_id"], name: "index_team_planning_plan_members_on_plan_id_and_person_id", unique: true
    t.index ["tenant_id", "person_id"], name: "index_team_planning_plan_members_on_tenant_id_and_person_id"
  end

  create_table "team_planning_plans", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.jsonb "name", null: false
    t.date "base_on", null: false
    t.uuid "created_by_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "scope_unit_ids", array: true
    t.date "archived_on"
    t.uuid "archived_by_id"
    t.datetime "base_known_at"
    t.datetime "archived_known_at"
    t.index ["tenant_id", "created_by_id"], name: "index_team_planning_plans_on_tenant_id_and_created_by_id"
  end

  create_table "team_planning_removed_scenario_tallies", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.integer "changes_held", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "plan_id"], name: "idx_on_tenant_id_plan_id_7b6d7ae4db"
  end

  create_table "team_planning_removed_scenarios", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.jsonb "name"
    t.string "relation"
    t.date "starts_on"
    t.date "ends_on"
    t.uuid "removed_by_id"
    t.datetime "removed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id", "plan_id"], name: "index_team_planning_removed_scenarios_on_tenant_id_and_plan_id"
  end

  create_table "team_planning_scenarios", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.uuid "plan_id", null: false
    t.uuid "parent_id"
    t.string "relation"
    t.jsonb "name"
    t.date "starts_on", null: false
    t.date "ends_on"
    t.uuid "forked_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "description"
    t.date "closed_on"
    t.uuid "closed_by_id"
    t.index ["tenant_id", "plan_id"], name: "index_team_planning_scenarios_on_tenant_id_and_plan_id"
  end

  create_table "tenant_retention_settings", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.integer "retention_years"
    t.boolean "scheduled_forgetting", default: false, null: false
    t.datetime "enabled_at"
    t.uuid "enabled_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["tenant_id"], name: "index_tenant_retention_settings_on_tenant_id", unique: true
  end

  create_table "tenant_setting_changes", id: :uuid, default: nil, force: :cascade do |t|
    t.uuid "tenant_id", null: false
    t.string "setting", null: false
    t.string "value", null: false
    t.datetime "changed_at", null: false
    t.index ["tenant_id", "setting", "changed_at"], name: "idx_on_tenant_id_setting_changed_at_01e4d5d272"
    t.check_constraint "setting::text <> 'min_group_size'::text OR value::text ~ '^[0-9]+$'::text", name: "tenant_setting_changes_min_group_size_whole"
    t.check_constraint "setting::text = ANY (ARRAY['time_zone'::character varying, 'min_group_size'::character varying]::text[])", name: "tenant_setting_changes_setting"
  end

  create_table "tenant_users", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.uuid "person_id"
    t.string "role", default: "member", null: false
    t.string "slack_user_id"
    t.uuid "tenant_id", null: false
    t.datetime "updated_at", null: false
    t.uuid "user_id"
    t.boolean "org_graph_editor", default: false, null: false
    t.datetime "forgotten_at"
    t.boolean "team_planner", default: false, null: false
    t.uuid "tied_person_id"
    t.index ["person_id"], name: "index_tenant_users_on_person_id"
    t.index ["tenant_id", "user_id"], name: "index_tenant_users_on_tenant_id_and_user_id", unique: true
    t.index ["tenant_id"], name: "index_tenant_users_on_tenant_id"
    t.index ["tied_person_id"], name: "index_tenant_users_on_tied_person_id", where: "(tied_person_id IS NOT NULL)"
    t.index ["user_id"], name: "index_tenant_users_on_user_id"
    t.check_constraint "forgotten_at IS NOT NULL OR user_id IS NOT NULL", name: "tenant_users_linked_unless_forgotten"
  end

  create_table "tenants", id: :uuid, default: nil, force: :cascade do |t|
    t.datetime "created_at", null: false
    t.jsonb "custom_theme", default: {}, null: false
    t.jsonb "eligible_label_translations", default: {}, null: false
    t.jsonb "hris_config", default: {}, null: false
    t.string "hris_credentials"
    t.jsonb "mastering_label_translations", default: {}, null: false
    t.string "name", null: false
    t.jsonb "performing_label_translations", default: {}, null: false
    t.jsonb "progressing_label_translations", default: {}, null: false
    t.jsonb "settings", default: {}, null: false
    t.string "slack_credentials"
    t.string "slack_team_id"
    t.string "slug", null: false
    t.string "theme", default: "default", null: false
    t.jsonb "underperforming_label_translations", default: {}, null: false
    t.datetime "updated_at", null: false
    t.jsonb "feedback_exchange_config", default: {}, null: false
    t.string "feedback_exchange_credentials"
    t.string "inbound_key_id"
    t.string "previous_inbound_key_id"
    t.jsonb "ai_config", default: {}, null: false
    t.string "ai_credentials"
    t.string "custom_domain"
    t.datetime "org_graph_people_projected_at"
    t.jsonb "org_graph_config", default: {}, null: false
    t.datetime "person_development_fed_at"
    t.datetime "pay_bands_changed_at"
    t.string "time_zone", default: "UTC", null: false
    t.jsonb "comparison_config", default: {}, null: false
    t.integer "hris_settings_generation", default: 0, null: false
    t.index ["custom_domain"], name: "index_tenants_on_custom_domain", unique: true
    t.index ["inbound_key_id"], name: "index_tenants_on_inbound_key_id", where: "(inbound_key_id IS NOT NULL)"
    t.index ["previous_inbound_key_id"], name: "index_tenants_on_previous_inbound_key_id", where: "(previous_inbound_key_id IS NOT NULL)"
    t.index ["slack_team_id"], name: "index_tenants_on_slack_team_id", unique: true, where: "(slack_team_id IS NOT NULL)"
    t.index ["slug"], name: "index_tenants_on_slug", unique: true
  end

  create_table "users", id: :uuid, default: nil, force: :cascade do |t|
    t.string "color_scheme", default: "auto", null: false
    t.datetime "created_at", null: false
    t.string "email", default: "", null: false
    t.string "encrypted_password", default: "", null: false
    t.datetime "external_notifications_disclosed_at"
    t.boolean "global_admin", default: false, null: false
    t.jsonb "notification_preferences", default: {}, null: false
    t.string "provider"
    t.datetime "remember_created_at"
    t.datetime "reset_password_sent_at"
    t.string "reset_password_token"
    t.string "uid"
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_users_on_email", unique: true
    t.index ["provider", "uid"], name: "index_users_on_provider_and_uid", unique: true, where: "(provider IS NOT NULL)"
    t.index ["reset_password_token"], name: "index_users_on_reset_password_token", unique: true
  end

  add_foreign_key "assessment_cycle_enrollments", "tenants"
  add_foreign_key "assessment_cycle_progress", "people", column: "aligned_by_id", on_delete: :nullify
  add_foreign_key "assessment_cycle_progress", "people", column: "alignment_started_by_id", on_delete: :nullify
  add_foreign_key "assessment_cycle_progress", "tenants"
  add_foreign_key "assessment_cycle_role_alignments", "tenants"
  add_foreign_key "assessment_cycles", "tenants"
  add_foreign_key "assessment_explorations", "tenants"
  add_foreign_key "assessment_level_ratings", "tenants"
  add_foreign_key "budget_lines", "tenants"
  add_foreign_key "calibration_session_members", "tenants"
  add_foreign_key "calibration_sessions", "tenants"
  add_foreign_key "event_store_events_in_streams", "event_store_events", column: "event_id", primary_key: "event_id"
  add_foreign_key "evidence_items", "people", column: "author_id", on_delete: :restrict
  add_foreign_key "evidence_items", "people", column: "edited_by_id", on_delete: :nullify
  add_foreign_key "evidence_items", "people", column: "withdrawn_by_id", on_delete: :nullify
  add_foreign_key "evidence_items", "tenants"
  add_foreign_key "evidence_links", "evidence_items", column: "evidence_id", on_delete: :cascade
  add_foreign_key "evidence_links", "people", column: "linked_by_id", on_delete: :nullify
  add_foreign_key "evidence_links", "people", column: "removed_by_id", on_delete: :nullify
  add_foreign_key "evidence_links", "tenants"
  add_foreign_key "evidence_placement_suggestions", "tenants"
  add_foreign_key "evidence_requests", "people", column: "requested_by_id", on_delete: :cascade
  add_foreign_key "evidence_requests", "people", column: "requestee_person_id", on_delete: :cascade
  add_foreign_key "evidence_requests", "tenants"
  add_foreign_key "exchange_rates", "tenants"
  add_foreign_key "feedback_drafts", "tenants"
  add_foreign_key "feedback_exchange_acks", "tenants"
  add_foreign_key "feedback_exchange_imports", "tenants"
  add_foreign_key "framework_behavioural_expectations", "tenants"
  add_foreign_key "framework_capabilities", "tenants"
  add_foreign_key "framework_capability_categories", "tenants"
  add_foreign_key "framework_capability_role_bindings", "tenants"
  add_foreign_key "framework_collaborators", "tenants"
  add_foreign_key "framework_explorer_graphs", "tenants"
  add_foreign_key "framework_levels", "tenants"
  add_foreign_key "framework_migration_mappings", "tenants"
  add_foreign_key "framework_publications", "tenant_users", column: "requested_by_id"
  add_foreign_key "framework_publications", "tenants"
  add_foreign_key "framework_role_families", "tenants"
  add_foreign_key "framework_role_illustrations", "tenants"
  add_foreign_key "framework_roles", "tenants"
  add_foreign_key "framework_states", "tenants"
  add_foreign_key "framework_suggested_edits", "people", column: "author_id", on_delete: :restrict
  add_foreign_key "framework_suggested_edits", "people", column: "reviewed_by", on_delete: :nullify
  add_foreign_key "framework_suggested_edits", "tenants"
  add_foreign_key "framework_suggestion_comments", "framework_suggestion_comments", column: "parent_id", on_delete: :restrict
  add_foreign_key "framework_suggestion_comments", "people", column: "author_id", on_delete: :restrict
  add_foreign_key "framework_suggestion_comments", "people", column: "deleted_by_id", on_delete: :nullify
  add_foreign_key "framework_suggestion_comments", "people", column: "edited_by_id", on_delete: :nullify
  add_foreign_key "framework_suggestion_comments", "tenants"
  add_foreign_key "hris_sync_issues", "noticed_events", column: "notice_event_id", on_delete: :nullify
  add_foreign_key "hris_sync_issues", "tenants"
  add_foreign_key "hris_unit_parent_proposals", "tenants"
  add_foreign_key "level_comparison_groups", "level_comparison_snapshots", column: "snapshot_id", on_delete: :cascade
  add_foreign_key "manager_assessment_delegations", "tenants"
  add_foreign_key "mcp_pending_approvals", "oauth_applications", column: "client_application_id"
  add_foreign_key "mcp_pending_approvals", "tenants"
  add_foreign_key "mcp_pending_approvals", "users"
  add_foreign_key "noticed_notifications", "noticed_events", column: "event_id", on_delete: :cascade
  add_foreign_key "oauth_access_grants", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_access_grants", "tenants"
  add_foreign_key "oauth_access_grants", "users", column: "resource_owner_id"
  add_foreign_key "oauth_access_tokens", "oauth_applications", column: "application_id"
  add_foreign_key "oauth_access_tokens", "tenants"
  add_foreign_key "oauth_access_tokens", "users", column: "resource_owner_id"
  add_foreign_key "org_fact_ages", "tenants"
  add_foreign_key "org_fact_periods", "tenants"
  add_foreign_key "org_fact_providers", "tenants"
  add_foreign_key "org_leavers", "tenants"
  add_foreign_key "org_memberships", "tenants"
  add_foreign_key "org_taxonomy_levels", "tenants"
  add_foreign_key "org_unit_activities", "tenants"
  add_foreign_key "org_unit_owners", "tenants"
  add_foreign_key "org_unit_successions", "tenants"
  add_foreign_key "org_units", "tenants"
  add_foreign_key "org_upcoming_leavings", "tenants"
  add_foreign_key "pay_bands", "tenants"
  add_foreign_key "people", "people", column: "manager_id"
  add_foreign_key "people", "tenants"
  add_foreign_key "person_development_comments", "people", column: "author_id", on_delete: :restrict
  add_foreign_key "person_development_comments", "people", column: "deleted_by_id", on_delete: :nullify
  add_foreign_key "person_development_comments", "people", column: "edited_by_id", on_delete: :nullify
  add_foreign_key "person_development_comments", "person_development_comments", column: "parent_id", on_delete: :restrict
  add_foreign_key "person_development_comments", "tenants"
  add_foreign_key "person_framework_assignments", "tenants"
  add_foreign_key "plan_encryption_keys", "tenants"
  add_foreign_key "planning_rule_defaults", "tenants"
  add_foreign_key "recorded_reporting_managers", "tenants"
  add_foreign_key "reference_currencies", "tenants"
  add_foreign_key "team_planning_plan_members", "tenants"
  add_foreign_key "team_planning_plans", "tenants"
  add_foreign_key "team_planning_scenarios", "tenants"
  add_foreign_key "tenant_retention_settings", "tenants"
  add_foreign_key "tenant_setting_changes", "tenants"
  add_foreign_key "tenant_users", "people"
  add_foreign_key "tenant_users", "tenants"
  add_foreign_key "tenant_users", "users"
end
