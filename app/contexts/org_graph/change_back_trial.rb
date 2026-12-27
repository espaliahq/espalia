# frozen_string_literal: true

# Stands in for both handlers a change back writes through, so a page runs the
# write's own inverses against one structure loaded for this alone, at its
# first command. Each of the structure's commands goes straight to it, so a
# later inverse meets what an earlier one put back; nothing is stored. The
# page checks rights itself, and a person's commands do nothing here, as
# trying them would read each person's stream on every row.
class OrgGraph::ChangeBackTrial
  STRUCTURE = %i[change_declaration_back change_withdrawal_back change_retirement_back change_move_back
                 retire_unit rename_unit move_unit change_unit_kind add_unit_owner remove_unit_owner].freeze
  PEOPLE = %i[set_membership end_membership move_membership].freeze

  # @yieldreturn [OrgGraph::StructureAggregate] a structure loaded for the trial alone
  def initialize(&load)
    @load = load
  end

  STRUCTURE.each do |command|
    define_method(command) { |*args, **options| structure.public_send(command, *args, **options) }
  end

  PEOPLE.each do |command|
    define_method(command) { |*, **| nil }
  end

  # The rights the held move needed are the page's to check; the structure takes the rest.
  def change_held_move_back(unit_id, parent_id, held:, **)
    structure.change_held_move_back(unit_id, parent_id, **)
  end

  # @return [Array] no ends lifted, as a person's commands do nothing here
  def lift_membership_caps(*, **) = []

  private

  def structure = @structure ||= @load.call
end
