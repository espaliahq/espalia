# frozen_string_literal: true

require "test_helper"

# A cap names its retirement on MembershipEndMoved. No projection reads those
# fields, so every end moved projects as it did before they existed. An end
# move written before it named its period projects as one that names it.
class OrgGraph::Projections::EndMovedShapeTest < ActiveSupport::TestCase
  CAP_FIELDS = %i[capped_by_id uncapped_on].freeze
  UUID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/

  should "project every reader's rows the same with or without the cap's fields" do
    with_fields = rows_after_caps
    without = strip_cap_fields { rows_after_caps }

    assert(with_fields[:moves].any? { it.data.key?(:capped_by_id) })
    assert(without[:moves].none? { it.data.key?(:capped_by_id) })
    assert_equal with_fields.except(:moves), without.except(:moves)
  end

  should "project an end move that names no period as one that names the period ending on the day it moves from" do
    with_period = rows_after_caps
    without = strip_cap_fields(%i[period_entered_by]) { rows_after_caps }

    assert(with_period[:moves].all? { it.data.key?(:period_entered_by) })
    assert(without[:moves].none? { it.data.key?(:period_entered_by) })
    assert_equal with_period.except(:moves), without.except(:moves)
  end

  private

  def rows_after_caps
    tenant = create(:tenant)
    ActsAsTenant.with_tenant(tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      level, payments, billing = Array.new(3) { SecureRandom.uuid_v7 }
      ada, grace = create_list(:person, 2, tenant:)
      structure.define_taxonomy([ { level_id: level, name: "Team" } ], effective_on: "2026-01-01")
      structure.create_unit(payments, "Payments", level_id: level, effective_on: "2026-01-01")
      structure.create_unit(billing, "Billing", level_id: level, effective_on: "2026-01-01")
      [ ada, grace ].each do |person|
        people.record_person(person.id, provider: "espalia", effective_on: "2026-02-01", employment_status: "employed")
        people.set_membership(person.id, billing, provider: "espalia", effective_on: "2026-02-01")
      end
      people.set_membership(ada.id, payments, provider: "espalia", effective_on: "2026-02-01")
      people.leave(ada.id, provider: "espalia", effective_on: "2026-06-30")
      people.leave(grace.id, provider: "espalia", effective_on: "2026-07-15")
      structure.retire_unit(billing, effective_on: "2026-07-10")
      people.leave(ada.id, provider: "espalia", effective_on: "2026-07-15")
      people.leave(ada.id, provider: "espalia", effective_on: "2026-07-20")

      labels = { ada.id => "ada", grace.id => "grace", payments => "payments", billing => "billing", level => "level" }
      {
        moves: [ ada, grace ].flat_map { moves_of(it, tenant) },
        activity: OrgUnitActivity.order(:position).map do |row|
          label(row.attributes.slice(*%w[unit_id event_type subject person_id other_unit_id provider before after effective_on]), labels)
        end,
        history: OrgFactPeriod.current.order(:subject_type, :fact, :effective_from, :key).map do |period|
          label(period.attributes.slice(*%w[subject_type subject_id fact key value provider effective_from effective_to]), labels)
        end.sort_by(&:to_s),
        members: OrgMembership.order(:unit_id, :person_id).map do |membership|
          label(membership.attributes.slice(*%w[unit_id person_id allocation role provider member_since effective_on]), labels)
        end.sort_by(&:to_s)
      }
    end
  end

  def moves_of(person, tenant)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant:))
         .of_type(OrgGraph::Events::MembershipEndMoved).to_a
  end

  def label(attributes, labels)
    JSON.parse(attributes.to_json.gsub(UUID) { labels.fetch(it, "<id>") })
  end

  def strip_cap_fields(fields = CAP_FIELDS, &block)
    original = OrgGraph::Events::MembershipEndMoved.method(:new)
    stripped = ->(data:, **rest) { original.call(data: data.except(*fields), **rest) }
    OrgGraph::Events::MembershipEndMoved.stub(:new, stripped, &block)
  end
end
