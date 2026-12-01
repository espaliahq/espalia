# frozen_string_literal: true

require "test_helper"

class WriteCatalogueTest < ActiveSupport::TestCase
  def set_columns(sql) = WriteCatalogue.send(:columns, "update", sql)

  should "read every top-level SET column, past a subquery's WHERE" do
    sql = 'UPDATE "people" SET "name" = (SELECT name FROM x WHERE id = 1), "manager_id" = 2 WHERE "people"."id" = 3'

    assert_equal %w[manager_id name], set_columns(sql)
  end

  should "not let a literal parenthesis or WHERE hide a later column" do
    assert_equal %w[manager_id name], set_columns(%q{UPDATE people SET name = '(', manager_id = 42 WHERE id = 1})
    assert_equal %w[manager_id name], set_columns(%q(UPDATE people SET name = 'x WHERE y', manager_id = 42))
    assert_equal %w[manager_id name], set_columns(%q{UPDATE people SET name = 'it''s (', manager_id = 42})
  end

  should "not read a comparison inside a value as a column" do
    sql = %q(UPDATE people SET name = CASE WHEN manager_id = 42 THEN 'A' ELSE 'B' END, status = 1 WHERE id = 1)

    assert_equal %w[name status], set_columns(sql)
  end

  should "read a quoted column name that holds an escaped quote" do
    assert_equal [ 'a"b' ], set_columns('UPDATE t SET "a""b" = 1')
  end

  should "record the columns an upsert updates on conflict, not every column it inserts" do
    sql = 'INSERT INTO "people" ("id","manager_id","name") VALUES ($1, $2, $3) ON CONFLICT ("id") DO UPDATE SET ' \
          'updated_at=(CASE WHEN ("people"."name" IS NOT DISTINCT FROM excluded."name") THEN "people".updated_at ' \
          'ELSE CURRENT_TIMESTAMP END),"name"=excluded."name" RETURNING "id"'

    assert_equal %w[name updated_at], WriteCatalogue.send(:conflict_updates, "upsert", sql)
    assert_empty WriteCatalogue.send(:conflict_updates, "insert", 'INSERT INTO "people" ("id") VALUES ($1)')
  end

  should "not take a value that reads DO UPDATE SET for the upsert's own clause" do
    sql = %q(INSERT INTO "t" ("a","b") VALUES ('x; ON CONFLICT DO UPDATE SET "zz" = 1','y') ) +
          %q(ON CONFLICT ("a") DO UPDATE SET "b"=excluded."b" RETURNING "id")

    assert_equal "upsert", WriteCatalogue.send(:operation, "insert", sql)
    assert_equal %w[b], WriteCatalogue.send(:conflict_updates, "upsert", sql)
  end

  should "end the SET clause at an update's top-level FROM" do
    sql = 'UPDATE "a" SET "x" = 1 FROM "b" INNER JOIN "c" ON "c"."tenant_id" = "b"."id" WHERE "a"."id" = "b"."id"'

    assert_equal %w[x], set_columns(sql)
  end

  should "tell a model's save from update_all and update_columns" do
    WriteCatalogue.send(:track_model_saves)
    person = create(:person)
    seen = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << WriteCatalogue.model_save?("people") if payload[:sql].start_with?("UPDATE")
    end

    person.update!(name: "Saved")
    Person.where(id: person.id).update_all(name: "Raw")
    person.update_columns(name: "Columns")
    WriteCatalogue.saving("tenant_users") { Person.where(id: person.id).update_all(name: "Inside another save") }

    assert_equal [ true, false, false, false ], seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  should "not mark a raw write a save's callback makes on the same table" do
    WriteCatalogue.send(:track_model_saves)
    person = create(:person)
    person.singleton_class.before_update { Person.where(id:).update_all(name: "From a callback") }
    seen = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << [ payload[:sql][/\A(UPDATE|INSERT INTO) "people"/], WriteCatalogue.model_save?("people") ] if payload[:sql].match?(/\A(UPDATE|INSERT INTO) "people"/)
    end

    person.update!(name: "Saved")
    create(:person)

    assert_equal [ [ 'UPDATE "people"', false ], [ 'UPDATE "people"', true ], [ 'INSERT INTO "people"', true ] ], seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  should "leave the hook that marks a model's save out of the write's frames" do
    WriteCatalogue.send(:track_model_saves)
    person = create(:person)
    frames = nil
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      frames ||= WriteCatalogue.send(:our_frames) if payload[:sql].start_with?("UPDATE")
    end

    person.update!(name: "Saved")

    assert_not_includes frames.map(&:path), Rails.root.join("test/support/write_catalogue.rb").to_s
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end
end
