# frozen_string_literal: true

# One change to a unit or to one of its memberships: who made it, or which
# provider, what changed from and to, when it took effect, and when the Org
# Graph learned of it. A move between units is an entry in each.
#
# An entry with no unit belongs to the whole organisation, such as an Org
# Graph editor grant or someone marked as left.
#
# Projected by {OrgGraph::Projections::UnitActivity}, and nothing else writes
# it. The id derives from the event and the unit, so a rebuild keeps it.
#
class OrgUnitActivity < ApplicationRecord
  include DeterministicId
  deterministic_id_from :event_id, :unit_id

  # The changes "change it back" can undo. Succeeding units reorganise the
  # structure, so it isn't among them. A retirement changes back whole, with the
  # structure it withdrew and the memberships it ended; a creation, by retiring
  # the unit again.
  REVERSIBLE = %w[
    MembershipSet MembershipEnded MembershipMoved UnitRenamed UnitMoved UnitKindChanged UnitOwnerAdded UnitOwnerRemoved
    UnitRetired UnitCreated
  ].freeze

  # Who may edit changes in the Org Graph's settings, so the feed only reports it.
  GRANTS = %w[OrgGraphEditorAdded OrgGraphEditorRemoved].freeze

  # A leaving or return marked in Espalia, which is undone by marking the other.
  STATUSES = %w[PersonLeft PersonReturned].freeze

  acts_as_tenant :tenant

  belongs_to :tenant
  # Optional, so a projection never fails on a row it doesn't own.
  belongs_to :unit, class_name: "OrgUnit", optional: true
  belongs_to :other_unit, class_name: "OrgUnit", optional: true
  belongs_to :person, optional: true
  belongs_to :actor, class_name: "Person", optional: true
  # The membership an actor with no person here acted through; gone once it is forgotten.
  belongs_to :actor_account, class_name: "TenantUser", optional: true

  # Every event carries a correlation id; the event's own id stands in for one
  # recorded without.

  # A unit's activity, newest first by when the Org Graph learned of it.
  #
  # @param unit_id [String]
  # @return [ActiveRecord::Relation<OrgUnitActivity>]
  def self.for_unit(unit_id)
    where(unit_id: unit_id.to_s.downcase).order(position: :desc)
  end

  # The organisation's own activity, which belongs to no unit, newest first.
  #
  # @return [ActiveRecord::Relation<OrgUnitActivity>]
  def self.for_organisation
    where(unit_id: nil).order(position: :desc)
  end

  # The id {DeterministicId} would give, which skips a row with a blank unit:
  # a rebuild then keeps an organisation-wide entry's id too.
  #
  # @param event_id [String]
  # @return [String]
  def self.organisation_wide_id(event_id)
    Digest::UUID.uuid_v5(DeterministicId::NAMESPACE, "#{name}:#{event_id}/")
  end

  # A unit's activity with the entries of one cause folded into one group,
  # newest first by each group's latest entry. A page never splits a group.
  #
  # @param unit_id [String, nil] nil for the organisation's own activity
  # @param page [Integer] from 1; anything lower reads as 1
  # @param per_page [Integer] groups per page
  # @return [Array<OrgUnitActivity::Group>]
  def self.feed(unit_id, page: 1, per_page: 25)
    one_snapshot do
      causes = latest_causes(unit_id).offset((page.to_i.clamp(1..) - 1) * per_page).limit(per_page).pluck(:cause_id)
      groups(unit_id, causes)
    end
  end

  # Runs a page's reads in one snapshot, so a rebuild committing between them
  # can't change what the page shows. A transaction already open has its own
  # isolation, which can't change.
  #
  # @yield the reads
  # @return [Object] what the block returns
  def self.one_snapshot(&)
    return yield if connection.transaction_open?

    transaction(isolation: :repeatable_read, &)
  end

  # A unit's causes, newest first by each one's latest entry, to pluck from.
  #
  # @param unit_id [String, nil] nil for the organisation's own activity
  # @return [ActiveRecord::Relation<OrgUnitActivity>] grouped by cause_id
  def self.latest_causes(unit_id)
    (unit_id ? for_unit(unit_id) : for_organisation).reorder(Arel.sql("MAX(position) DESC")).group(:cause_id)
  end

  # @param unit_id [String, nil] nil for the organisation's own activity
  # @param causes [Array<String>] in the order to give them
  # @return [Array<OrgUnitActivity::Group>] one per cause that still has entries
  def self.groups(unit_id, causes)
    parts = (unit_id ? for_unit(unit_id) : for_organisation).where(cause_id: causes).group_by(&:cause_id)
    causes.filter_map { |cause| parts[cause] }.map { OrgUnitActivity::Group.new(it) }
  end

  # Every entry, in any unit, written under one cause.
  #
  # @param cause_id [String]
  # @return [ActiveRecord::Relation<OrgUnitActivity>]
  def self.caused_by(cause_id)
    where(cause_id: cause_id.to_s).order(position: :desc)
  end

  # @return [Boolean]
  def reversible? = REVERSIBLE.include?(event_type)

  # @return [Boolean]
  def grant? = GRANTS.include?(event_type)

  # @return [Boolean]
  def status? = STATUSES.include?(event_type)

  # @return [Boolean] whether it moved the date of a return someone was already back from
  def corrected_return? = event_type == "PersonReturned" && after.is_a?(Hash) && after.key?("replaces_return")

  # @param apart_from [String, nil] a cause whose own later changes don't count
  # @param passing_over [Array<String>] event ids whose change backs don't count either
  # @return [Boolean] true when nothing has changed the same fact since
  def latest?(apart_from: nil, passing_over: []) = !later_changes(apart_from:, passing_over:).exists?

  # @param apart_from [String, nil] a cause whose own later changes don't count
  # @param passing_over [Array<String>] event ids whose change backs don't count either
  # @return [OrgUnitActivity, nil] the first change to the same fact since
  def next_change(apart_from: nil, passing_over: []) = later_changes(apart_from:, passing_over:).order(:position).first

  def later_changes(apart_from:, passing_over:)
    later = self.class.where(unit_id:, subject:).where(position: (position + 1)..)
    later = later.where.not(cause_id: apart_from) if apart_from
    later = later.where(changes_back_id: nil).or(later.where.not(changes_back_id: passing_over)) if passing_over.any?
    later
  end
  private :later_changes

  # @return [Boolean]
  def changed_back? = changed_back_by_id.present?

  # Its change back was itself changed back, an even number of times over, so it is in force again.
  #
  # @return [Boolean]
  def redone? = change_backs.then { it.any? && it.size.even? }

  # Every change back traced to this entry on its own fact, each with whether it restored the entry's value.
  def traced_steps
    found, frontier, restores = [], [ event_id ], true
    while frontier.any?
      rows = self.class.where(changes_back_id: frontier).to_a
      traced_dates.merge!(rows.to_h { [ it.event_id, it.effective_on ] })
      traced_targets.merge!(rows.to_h { [ it.event_id, it.changes_back_id ] })
      restores = !restores
      found.concat(rows.select { it.unit_id == unit_id && it.subject == subject }.map { [ it, restores ] })
      frontier = rows.map(&:event_id).uniq
    end
    found
  end
  private :traced_steps

  # History reads a step's target's day from the target itself, whichever unit or fact its row sits on.
  def traced_dates = @traced_dates ||= { event_id => effective_on }

  private :traced_dates

  # The days its value starts or stops being in force, replaying each step as dated history writes it: a
  # change back on its target's own day withdraws the target and every change back traced to it, and any
  # other step puts its value on the day history dates it. Each day is given as its step's own day.
  def in_force_days = @in_force_days ||= in_force_points.map { [ it[:on], it[:value] ] }

  # The day dated history puts the last standing step of this entry's chain on, the day after its own for those
  # it dates so. Nil once every step is withdrawn.
  #
  # @return [Date, nil]
  def last_dated_on = in_force_points.last&.fetch(:dated)

  def in_force_points
    @in_force_points ||= standing_steps.then do |steps|
      steps.each_with_object([]) do |(step, value), points|
        on = step.effective_on
        dated = DATED_NEXT_DAY.include?(step.event_type) ? on + 1 : on
        withdrawing = !step.equal?(self) && traced_dates[step.changes_back_id] == on
        points.reject! { traced_from?(it[:id], step.changes_back_id) } if withdrawing
        next if withdrawing && (points.select { it[:dated] <= dated }.max_by { it[:dated] }&.fetch(:value) || false) == value

        points.reject! { it[:dated] == dated }
        points << { dated:, on:, value:, id: step.event_id }
      end.sort_by { it[:dated] }
    end
  end
  private :in_force_days, :in_force_points

  # History folds an owner or a membership without a withdrawn withdrawal, since stepping can't bring back what the
  # first withdrawal took.
  def standing_steps
    steps = [ [ self, true ], *traced_steps ].sort_by { it.first.position }
    return steps unless REFOLDED.include?(event_type)

    taken = OrgGraph::Withdrawal.withdrawn_withdrawals(steps.map { |(step)| [ step.event_id, step.effective_on.to_s, step.changes_back_id ] })
    steps.reject { |(step)| taken.include?(step.event_id) }
  end
  private :standing_steps

  REFOLDED = OrgGraph::Projections::History::REFOLDED.map { it.name.demodulize }.freeze
  private_constant :REFOLDED

  # Whether a step is the target or a change back traced to it, however many steps on.
  def traced_from?(event_id, target_id)
    event_id == target_id || (event_id != self.event_id && traced_from?(traced_targets.fetch(event_id), target_id))
  end

  def traced_targets = @traced_targets ||= {}
  private :in_force_days

  # Each change back in turn: this entry's latest, then that one's, and so on.
  #
  # @return [Array<OrgUnitActivity>]
  def change_backs
    @change_backs ||= [].tap do |chain|
      while (id = (chain.last || self).changed_back_by_id) && (step = self.class.find_by(event_id: id))
        chain << step
      end
    end
  end

  # The first day this entry's value is in force, as its change backs and their own leave it. Nil once
  # nothing leaves it in force.
  #
  # @return [Date, nil]
  def in_force_from = in_force_days.find { |_day, in_force| in_force }&.first

  # The first day of the stretch it is still in force for. Nil once that stretch has ended.
  #
  # @return [Date, nil]
  def in_force_again_from
    return unless in_force_days.last&.last

    in_force_days.each_cons(2).reverse_each.find { |(_, was), (_, now)| now && !was }&.last&.first || in_force_from
  end

  # Out of force again on a day after it first came into force, or never in force as its own fact's steps
  # leave it, so one change back can't undo it on every day.
  #
  # @return [Boolean]
  def out_of_force_again? = in_force_again_from.nil? || in_force_days.map(&:last).drop_while(&:!).include?(false)

  # Dated history puts these on the day after their own.
  DATED_NEXT_DAY = %w[MembershipEnded MembershipEndMoved UnitRetired UnitReinstated UnitOwnerRemoved PersonLeft].freeze

  # In force again from a later day than its own, where dated history dates it and its change back a day
  # apart, so no day for one more change back lands on the day its restoration took effect.
  #
  # @return [Boolean]
  def dated_apart?
    back = change_backs.first
    back.present? && DATED_NEXT_DAY.include?(event_type) != DATED_NEXT_DAY.include?(back.event_type) &&
      in_force_again_from != effective_on
  end

  # The event ids of every change back traced to these events, however many steps on.
  #
  # @param event_ids [Array<String>]
  # @return [Array<String>]
  def self.change_backs_of(event_ids)
    found = []
    frontier = event_ids
    while (frontier = where(changes_back_id: frontier).distinct.pluck(:event_id) - found).any?
      found.concat(frontier)
    end
    found
  end
end
