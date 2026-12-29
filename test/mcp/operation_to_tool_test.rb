# frozen_string_literal: true

require "test_helper"

# Unit tests for the Operation → MCP tool descriptor conversion. The committed
# snapshot (tool_registry_snapshot_test.rb) pins the real tool surface; this
# file exercises the conversion rules themselves, including shapes no shipped
# Operation uses yet.
class Mcp::OperationToToolTest < ActiveSupport::TestCase
  UnconstrainedFixture = Class.new(Operations::Base) do
    parameter :framework_id, String, required: true
    parameter :name, String
    def policy_check = nil
    def perform = nil
  end

  OneGroupFixture = Class.new(Operations::Base) do
    parameter :framework_id, String, required: true
    parameter :capability_id, String
    parameter :illustration_id, String
    requires_any_of :capability_id, :illustration_id
    def policy_check = nil
    def perform = nil
  end

  TwoGroupFixture = Class.new(Operations::Base) do
    parameter :a, String
    parameter :b, String
    parameter :c, String
    parameter :d, String
    requires_any_of :a, :b
    requires_any_of :c, :d
    def policy_check = nil
    def perform = nil
  end

  BlankFixture = Class.new(Operations::Base) do
    parameter :name, String, allow_blank: false
    parameter :description, String
    parameter :level, Integer, allow_blank: false
    def policy_check = nil
    def perform = nil
  end

  context "allow_blank" do
    # `\S` is the exact complement of String#blank?, so the advertised rule and
    # the enforced one agree on whitespace-only input rather than approximating.
    should "advertise a non-blank string precisely" do
      assert_equal(
        { type: "string", minLength: 1, pattern: "\\S" },
        schema_for(BlankFixture)[:properties]["name"]
      )
    end

    should "leave a clearable string unconstrained" do
      assert_equal({ type: "string" }, schema_for(BlankFixture)[:properties]["description"])
    end

    # minLength/pattern are meaningless for a non-string — don't emit them.
    should "not emit a string constraint for a non-string parameter" do
      assert_equal({ type: "integer" }, schema_for(BlankFixture)[:properties]["level"])
    end
  end

  ExplicitSchemaFixture = Class.new(Operations::Base) do
    parameter :anchor_id, String, allow_blank: false,
                                  schema: { type: "string", description: "Which one." }
    parameter :kind, String, allowed: %w[a b], schema: { description: "Which kind." }
    parameter :payload, Hash, allow_blank: false, schema: { type: "object", properties: {} }
    def policy_check = nil
    def perform = nil
  end

  # An explicit `schema:` describes shape; it must not silently discard the
  # constraints the other flags imply, or the published schema accepts input
  # the operation then rejects.
  context "an explicit schema fragment" do
    should "layer over the derived blank constraint, not replace it" do
      assert_equal(
        { type: "string", minLength: 1, pattern: "\\S", description: "Which one." },
        schema_for(ExplicitSchemaFixture)[:properties]["anchor_id"]
      )
    end

    should "keep a derived enum" do
      assert_equal(
        { type: "string", enum: %w[a b], description: "Which kind." },
        schema_for(ExplicitSchemaFixture)[:properties]["kind"]
      )
    end

    should "use the type's own emptiness keyword" do
      assert_equal(
        { type: "object", minProperties: 1, properties: {} },
        schema_for(ExplicitSchemaFixture)[:properties]["payload"]
      )
    end
  end

  StringKeyedSchemaFixture = Class.new(Operations::Base) do
    parameter :payload, Hash, schema: {
      "type" => "object",
      "properties" => { "name" => { "type" => "string" } },
      "additionalProperties" => false
    }
    def policy_check = nil
    def perform = nil
  end

  # A fragment written with String keys must merge exactly like a Symbol-keyed
  # one. Left un-normalised, `"type"` sits ALONGSIDE the derived `:type` and the
  # descriptor serialises with a duplicate JSON key.
  context "a string-keyed schema fragment" do
    should "override the derived key rather than duplicate it" do
      assert_equal(
        { type: "object", properties: { name: { type: "string" } }, additionalProperties: false },
        schema_for(StringKeyedSchemaFixture)[:properties]["payload"]
      )
    end

    should "serialise to JSON without a duplicate-key warning" do
      assert_silent { Mcp::OperationToTool.call(StringKeyedSchemaFixture).to_json }
    end
  end

  context "cross-parameter constraints" do
    should "emit no anyOf when the operation declares none" do
      schema = schema_for(UnconstrainedFixture)

      assert_not schema.key?(:anyOf)
      assert_not schema.key?(:allOf)
      assert_equal %w[framework_id], schema[:required]
    end

    should "emit a bare anyOf for a single group" do
      schema = schema_for(OneGroupFixture)

      assert_equal(
        [ { required: [ "capability_id" ] }, { required: [ "illustration_id" ] } ],
        schema[:anyOf]
      )
      # The flat required list is unaffected — the two are ANDed by JSON Schema.
      assert_equal %w[framework_id], schema[:required]
    end

    # Several groups must ALL hold. Flattening their branches into one anyOf
    # would say "satisfy any one group", which is weaker than declared.
    should "nest several groups under allOf, not flatten them" do
      schema = schema_for(TwoGroupFixture)

      assert_not schema.key?(:anyOf)
      assert_equal(
        [
          { anyOf: [ { required: [ "a" ] }, { required: [ "b" ] } ] },
          { anyOf: [ { required: [ "c" ] }, { required: [ "d" ] } ] }
        ],
        schema[:allOf]
      )
    end

    # additionalProperties: false does not see into anyOf/allOf subschemas, so a
    # branch declaring a NEW property name would have it rejected as additional.
    # (An if/then subschema may constrain a name already declared at the top
    # level — see the requires_when context below.)
    should "keep every anyOf branch to required alone" do
      branches = schema_for(OneGroupFixture)[:anyOf] +
                 schema_for(TwoGroupFixture)[:allOf].flat_map { |g| g[:anyOf] }

      branches.each { |branch| assert_equal [ :required ], branch.keys }
    end
  end

  ExactlyOneFixture = Class.new(Operations::Base) do
    parameter :to_unit_id, String
    parameter :to_position_id, String
    exactly_one_of :to_unit_id, :to_position_id
    def policy_check = nil
    def perform = nil
  end

  ExactlyOneAndAnyOfFixture = Class.new(Operations::Base) do
    parameter :a, String
    parameter :b, String
    parameter :c, String
    parameter :d, String
    requires_any_of :a, :b
    exactly_one_of :c, :d
    def policy_check = nil
    def perform = nil
  end

  context "exactly_one_of" do
    should "emit a bare oneOf for a single group, each branch required alone" do
      assert_equal [ { required: [ "to_unit_id" ] }, { required: [ "to_position_id" ] } ], schema_for(ExactlyOneFixture)[:oneOf]
    end

    should "nest beside the other constraints under allOf" do
      assert_equal(
        [
          { anyOf: [ { required: [ "a" ] }, { required: [ "b" ] } ] },
          { oneOf: [ { required: [ "c" ] }, { required: [ "d" ] } ] }
        ],
        schema_for(ExactlyOneAndAnyOfFixture)[:allOf]
      )
    end
  end

  ConditionalFixture = Class.new(Operations::Base) do
    parameter :evidence_type, String, required: true, allowed: %w[note other]
    parameter :custom_type_label, String
    requires_when :custom_type_label, if: :evidence_type, equals: "other"
    def policy_check = nil
    def perform = nil
  end

  InSetConditionalFixture = Class.new(Operations::Base) do
    parameter :mapping_type, String, allowed: %w[same evolved split]
    parameter :to_stable_id, String
    parameter :level_ordinal, Integer
    requires_when :to_stable_id, if: :mapping_type, in: %w[evolved split]
    requires_when :level_ordinal, if: :mapping_type, equals: "split"
    def policy_check = nil
    def perform = nil
  end

  OneValueInFixture = Class.new(Operations::Base) do
    parameter :kind, String
    parameter :label, String
    requires_when :label, if: :kind, in: %w[b]
    def policy_check = nil
    def perform = nil
  end

  MixedConstraintFixture = Class.new(Operations::Base) do
    parameter :kind, String, allowed: %w[a b]
    parameter :label, String
    parameter :name, String
    requires_any_of :label, :name
    requires_when :label, if: :kind, equals: "b"
    def policy_check = nil
    def perform = nil
  end

  context "requires_when" do
    should "emit a bare if/then for a single equals declaration" do
      schema = schema_for(ConditionalFixture)

      assert_not schema.key?(:allOf)
      assert_equal(
        { properties: { "evidence_type" => { const: "other" } }, required: [ "evidence_type" ] },
        schema[:if]
      )
    end

    # The runtime demands present-and-non-blank, so the branch must say both —
    # otherwise the schema accepts `custom_type_label: ""` the op then rejects.
    should "require the dependent AND constrain it non-blank" do
      assert_equal(
        {
          required: [ "custom_type_label" ],
          properties: { "custom_type_label" => { minLength: 1, pattern: "\\S" } }
        },
        schema_for(ConditionalFixture)[:then]
      )
    end

    # const and a single-entry enum say the same thing, so the shape follows the
    # value count — `equals: "x"` and `in: ["x"]` publish identically.
    should "emit enum for a multi-value match and const for a single-value one" do
      branches = schema_for(InSetConditionalFixture)[:allOf]

      assert_equal({ enum: %w[evolved split] }, branches.first[:if][:properties]["mapping_type"])
      assert_equal({ const: "split" }, branches.last[:if][:properties]["mapping_type"])
    end

    should "publish a one-value in: identically to equals:" do
      assert_equal({ const: "b" }, schema_for(OneValueInFixture)[:if][:properties]["kind"])
    end

    # minLength/pattern are meaningless for a non-string dependent.
    should "omit string keywords for a non-string dependent" do
      branch = schema_for(InSetConditionalFixture)[:allOf].last

      assert_equal({ required: [ "level_ordinal" ] }, branch[:then])
    end

    should "nest a requires_any_of group and a conditional together under allOf" do
      schema = schema_for(MixedConstraintFixture)

      assert_not schema.key?(:anyOf)
      assert_not schema.key?(:if)
      assert_equal(
        [ { anyOf: [ { required: [ "label" ] }, { required: [ "name" ] } ] } ],
        schema[:allOf].select { |c| c.key?(:anyOf) }
      )
      assert_equal 1, schema[:allOf].count { |c| c.key?(:if) }
    end

    # An instance that omits the trigger must not match the `if` vacuously and
    # get held to the `then` branch.
    should "require the trigger key inside the if branch" do
      assert_equal [ "evidence_type" ], schema_for(ConditionalFixture)[:if][:required]
    end
  end

  DependentRequiredFixture = Class.new(Operations::Base) do
    parameter :mapping_type, String
    parameter :to_stable_id, String
    parameter :reason, String
    parameter :note, String
    dependent_required :to_stable_id, requires: :mapping_type
    dependent_required :reason, requires: :note
    def policy_check = nil
    def perform = nil
  end

  OneDependentRequiredFixture = Class.new(Operations::Base) do
    parameter :mapping_type, String
    parameter :to_stable_id, String
    dependent_required :to_stable_id, requires: :mapping_type
    def policy_check = nil
    def perform = nil
  end

  context "dependent_required" do
    should "emit a bare dependentRequired for a single declaration" do
      schema = schema_for(OneDependentRequiredFixture)

      assert_not schema.key?(:allOf)
      assert_equal({ "to_stable_id" => [ "mapping_type" ] }, schema[:dependentRequired])
    end

    # The keyword's native shape is a map, so several declarations merge into
    # one object rather than each claiming its own allOf branch.
    should "merge several declarations into one dependentRequired object" do
      schema = schema_for(DependentRequiredFixture)

      assert_not schema.key?(:allOf)
      assert_equal(
        { "to_stable_id" => [ "mapping_type" ], "reason" => [ "note" ] },
        schema[:dependentRequired]
      )
    end
  end

  MustBeFixture = Class.new(Operations::Base) do
    parameter :role, String, allowed: %w[role_lead viewer]
    parameter :scope_type, String, allowed: %w[role capability]
    requires_when :scope_type, if: :role, equals: "role_lead", must_be: "role"
    def policy_check = nil
    def perform = nil
  end

  context "requires_when must_be:" do
    # `const` is strictly stronger than the non-blank keywords, so it replaces
    # them rather than piling up alongside.
    should "publish the pin as const instead of the non-blank keywords" do
      assert_equal(
        { required: [ "scope_type" ], properties: { "scope_type" => { const: "role" } } },
        schema_for(MustBeFixture)[:then]
      )
    end

    FalsePinFixture = Class.new(Operations::Base) do
      parameter :role, String
      parameter :is_entry, :boolean
      requires_when :is_entry, if: :role, equals: "role_lead", must_be: false
      def policy_check = nil
      def perform = nil
    end

    # `false` is a real pin, not the "no pin declared" nil — a truthiness check
    # anywhere in the emission would silently downgrade it to non-blank keywords.
    should "publish a false pin as const false" do
      assert_equal(
        { required: [ "is_entry" ], properties: { "is_entry" => { const: false } } },
        schema_for(FalsePinFixture)[:then]
      )
    end

    # The pin lives in the `then` branch only — the property itself still
    # accepts either enum value, since another role may legitimately use one.
    should "leave the top-level property's enum intact" do
      assert_equal(
        { type: "string", enum: %w[role capability] },
        schema_for(MustBeFixture)[:properties]["scope_type"]
      )
    end
  end

  ProhibitionFixture = Class.new(Operations::Base) do
    parameter :mapping_type, String, allowed: %w[same evolved archived]
    parameter :to_stable_id, String
    forbids_when :to_stable_id, if: :mapping_type, in: %w[same archived]
    def policy_check = nil
    def perform = nil
  end

  PairedConditionalFixture = Class.new(Operations::Base) do
    parameter :mapping_type, String, allowed: %w[same evolved]
    parameter :to_stable_id, String
    requires_when :to_stable_id, if: :mapping_type, equals: "evolved"
    forbids_when :to_stable_id, if: :mapping_type, equals: "same"
    def policy_check = nil
    def perform = nil
  end

  context "forbids_when" do
    should "emit a bare if/then for a single declaration" do
      schema = schema_for(ProhibitionFixture)

      assert_not schema.key?(:allOf)
      assert_equal(
        { properties: { "mapping_type" => { enum: %w[same archived] } }, required: [ "mapping_type" ] },
        schema[:if]
      )
    end

    # `not: { required: [dep] }` objects to the property existing at all, which
    # is exactly what the runtime rejects — no per-type "must be empty" weakening.
    should "forbid the dependent outright in the then branch" do
      assert_equal({ not: { required: [ "to_stable_id" ] } }, schema_for(ProhibitionFixture)[:then])
    end

    # The two halves of one parameter's rule are independent constraints that
    # must BOTH hold, so they nest rather than flatten.
    should "nest a paired requires_when and forbids_when under allOf" do
      branches = schema_for(PairedConditionalFixture)[:allOf]

      assert_equal 2, branches.size
      assert_equal(
        [ { required: [ "to_stable_id" ], properties: { "to_stable_id" => { minLength: 1, pattern: "\\S" } } },
          { not: { required: [ "to_stable_id" ] } } ],
        branches.map { |b| b[:then] }
      )
      assert_equal(
        [ { const: "evolved" }, { const: "same" } ],
        branches.map { |b| b[:if][:properties]["mapping_type"] }
      )
    end

    should "require the trigger key inside the if branch" do
      assert_equal [ "mapping_type" ], schema_for(ProhibitionFixture)[:if][:required]
    end
  end

  private

  # @param operation_class [Class<Operations::Base>]
  # @return [Hash] the tool descriptor's inputSchema
  def schema_for(operation_class)
    Mcp::OperationToTool.call(operation_class)[:inputSchema]
  end
end
