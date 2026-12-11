# frozen_string_literal: true

require "test_helper"

class Hris::FieldTest < ActiveSupport::TestCase
  should "refuse a kind other than list or text" do
    assert_raises(ArgumentError) { Hris::Field.new(id: "work.site", name: "Site", kind: :date) }
  end

  should "default to no values and freeze the ones it is given" do
    assert_empty Hris::Field.new(id: "root.id", name: "Employee ID", kind: :text).values
    assert_predicate Hris::Field.new(id: "work.site", name: "Site", kind: :list, values: []).values, :frozen?
  end

  should "round-trip through a plain hash, checks included" do
    field = Hris::Field.new(id: "work.site", name: "Site", kind: :list, values: [ Hris::Field::Value.new(id: "1", name: "Sydney") ])

    loaded = Hris::Field.from_h(field.to_h)

    assert_equal field, loaded
    assert_predicate loaded.values, :frozen?
    assert_raises(ArgumentError) { Hris::Field.from_h(field.to_h.merge(kind: :date)) }
  end

  should "round-trip its category and field type" do
    field = Hris::Field.new(id: "work.site", name: "Site", kind: :list, category: "work", field_type: "list")

    assert_equal field, Hris::Field.from_h(field.to_h)
  end

  context "#selectable?" do
    should "take a work field of a list or text type" do
      %w[list multi-list hierarchy-list text].each do |field_type|
        assert_predicate field(category: "work", field_type:), :selectable?, field_type
      end
    end

    should "refuse a work field of any other type" do
      %w[date number currency employee-reference].each do |field_type|
        assert_not_predicate field(category: "work", field_type:), :selectable?, field_type
      end
    end

    should "refuse a field outside the allowed categories" do
      %w[root home address].each do |category|
        assert_not_predicate field(category:, field_type: "text"), :selectable?, category
      end
    end

    should "refuse a field the provider sent without a category or a type" do
      assert_not_predicate field(category: nil, field_type: "text"), :selectable?
      assert_not_predicate field(category: "work", field_type: nil), :selectable?
      assert_not_predicate Hris::Field.new(id: "work.site", name: "Site", kind: :text), :selectable?
    end
  end

  private

  def field(category:, field_type:)
    Hris::Field.new(id: "work.custom", name: "Custom", kind: :text, category:, field_type:)
  end
end
