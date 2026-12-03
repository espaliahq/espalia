# frozen_string_literal: true

require "test_helper"

# Every Org Graph write that takes an id, date or amount from its form
# (#726). A nested or repeated value must be refused and write nothing: one
# read as absent would quietly mean today, the top of the tree or the default
# allocation. Each write is first shown to go through with plain values, so a
# refusal here is the poisoned value's doing.
class Tenant::OrgGraphWriteParamsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  POISONS = [ { x: "y" }, [ "zz9" ] ].freeze

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    admin = create(:user)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: admin, role: :admin) }
    sign_in admin
    get tenant_org_graph_path # the first request links the account, an event of its own
  end

  def today = Date.current.iso8601

  def events = Rails.configuration.event_store.read.count

  def poison(params, path, value)
    params.deep_dup.tap { |copy| path[0...-1].reduce(copy) { |hash, key| hash[key] }[path.last] = value }
  end

  # @param keys [Array<Symbol, Array<Symbol>>] the params to poison, a nested one as a path
  # @param choices [Array<Symbol>] params that hold a set of choices, poisoned as a plain value
  # @yield returns `[verb, path, params]` for a write that goes through
  def self.write(name, keys, choices: [], &request)
    should "refuse #{name} when an id or date in it isn't a plain value, and write nothing" do
      verb, path, params = instance_exec(&request)
      poisoned = keys.map { Array(it) }.product(POISONS) + choices.map { [ it ] }.product([ "x", [ "zz9" ] ])

      poisoned.each do |key, value|
        before = events
        send(verb, path, params: poison(params, key, value))

        assert response.redirect? || response.bad_request?, "#{name}: #{key.join('.')}=#{value.inspect} answered #{response.status}"
        assert_equal before, events, "#{name} wrote with #{key.join('.')}=#{value.inspect}"
      end

      before = events
      send(verb, path, params:)
      assert_operator events, :>, before, "#{name} wrote nothing with plain values"
    end
  end

  write "adding members", %i[person_ids effective_on allocation role] do
    [ :post, tenant_org_unit_members_path(@org[:checkout]),
      { person_ids: [ @org[:ezra].id ], effective_on: today, allocation: "50", role: "Analyst" } ]
  end

  write "changing a member", %i[unit_id effective_on] do
    [ :patch, tenant_org_unit_member_path(@org[:checkout], @org[:cyril].id),
      { unit_id: @org[:payments], effective_on: today } ]
  end

  write "removing a member", %i[effective_on] do
    [ :delete, tenant_org_unit_member_path(@org[:payments], @org[:dot].id), { effective_on: today } ]
  end

  write "adding owners", %i[person_ids effective_on] do
    [ :post, tenant_org_unit_owners_path(@org[:platform]), { person_ids: [ @org[:ezra].id ], effective_on: today } ]
  end

  write "removing an owner", %i[effective_on] do
    post tenant_org_unit_owners_path(@org[:platform]), params: { person_ids: [ @org[:ezra].id ] }
    [ :delete, tenant_org_unit_owner_path(@org[:platform], @org[:ezra].id), { effective_on: today } ]
  end

  write "retiring a unit", %i[effective_on] do
    [ :post, tenant_org_unit_retirement_path(@org[:payments]), { effective_on: today } ]
  end

  write "merging a unit", %i[into_unit_id effective_on] do
    [ :post, tenant_org_unit_merge_path(@org[:payments]), { into_unit_id: @org[:platform], effective_on: today } ]
  end

  write "splitting a unit", %i[effective_on] do
    [ :post, tenant_org_unit_split_path(@org[:platform]), { names: %w[Web Mobile], effective_on: today } ]
  end

  write "declaring a structure", %i[effective_on] do
    [ :post, tenant_org_unit_structure_declaration_path(@org[:checkout]),
      { start: "fresh", names: { @org[:squad] => "Group" }, effective_on: today } ]
  end

  write "copying a structure", %i[effective_on], choices: %i[conversion] do
    [ :post, tenant_org_unit_structure_declaration_path(@org[:checkout]),
      { start: "copy", conversion: { @org[:squad] => @org[:squad] }, effective_on: today } ]
  end

  write "withdrawing a structure", %i[effective_on], choices: %i[conversion] do
    post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "fresh", names: { @org[:squad] => "Group" } }
    group = ActsAsTenant.with_tenant(@tenant) { OrgGraph::UnitsOverview.new.structures.fetch(@org[:checkout]).sole }
    [ :post, tenant_org_unit_structure_withdrawal_path(@org[:checkout]),
      { conversion: { group.id => @org[:squad] }, effective_on: today } ]
  end

  write "withdrawing a structure nothing needs converting from", %i[effective_on], choices: %i[conversion] do
    post tenant_org_unit_structure_declaration_path(@org[:platform]), params: { start: "fresh", names: [ "Group" ] }
    [ :post, tenant_org_unit_structure_withdrawal_path(@org[:platform]), { effective_on: today } ]
  end

  write "moving a unit", %i[parent_id effective_on], choices: %i[conversion] do
    post tenant_org_unit_structure_declaration_path(@org[:checkout]), params: { start: "fresh", names: { @org[:squad] => "Group" } }
    group = ActsAsTenant.with_tenant(@tenant) { OrgGraph::UnitsOverview.new.structures.fetch(@org[:checkout]).sole }
    [ :post, tenant_org_unit_structure_move_path(@org[:platform]),
      { parent_id: @org[:checkout], conversion: { @org[:team] => group.id }, effective_on: today } ]
  end

  write "moving a unit from its drawer", [ %i[org_unit parent_id], :effective_on ] do
    [ :patch, tenant_org_unit_path(@org[:payments]), { org_unit: { parent_id: @org[:platform] }, effective_on: today } ]
  end

  write "giving a person a membership", %i[unit_id effective_on allocation role] do
    [ :post, tenant_org_person_memberships_path(@org[:ezra]),
      { unit_id: @org[:platform], effective_on: today, allocation: "50", role: "Analyst" } ]
  end

  write "changing a person's membership", %i[unit_id effective_on] do
    [ :patch, tenant_org_person_membership_path(@org[:brook], @org[:platform]),
      { unit_id: @org[:payments], effective_on: today } ]
  end

  write "ending a person's membership", %i[effective_on] do
    [ :delete, tenant_org_person_membership_path(@org[:brook], @org[:platform]), { effective_on: today } ]
  end

  write "confirming a fact", %i[unit_id] do
    [ :post, tenant_org_person_confirmations_path(@org[:dot]), { facts: [ "membership" ], unit_id: @org[:payments] } ]
  end

  write "changing an entry back", %i[entry_id] do
    entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(@org[:platform]).first }
    [ :post, change_back_tenant_org_graph_path, { entry_id: entry.id } ]
  end

  context "as a tenant member" do
    setup do
      member = create(:user)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: member, role: :member) }
      sign_in member
      get tenant_org_graph_path
    end

    should "refuse a write before reading its values, plain or not, and write nothing" do
      before = events
      [ [ :post, tenant_org_unit_structure_move_path(@org[:platform]), { parent_id: { x: "y" }, effective_on: today } ],
        [ :post, tenant_org_unit_members_path(@org[:checkout]), { person_ids: [ @org[:ezra].id ], effective_on: [ "zz9" ] } ],
        [ :patch, tenant_org_unit_path(@org[:payments]), { org_unit: { parent_id: @org[:platform] }, effective_on: today } ] ]
        .each do |verb, path, params|
          send(verb, path, params:)

          assert_redirected_to root_path
          assert_equal "You are not authorized to perform this action.", flash[:alert]
        end
      assert_equal before, events
    end
  end
end
