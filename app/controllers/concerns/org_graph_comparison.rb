# frozen_string_literal: true

# The window "Compare with a date" (#139) reads, kept in the URL as from, to
# and by. Every Org Graph screen reads it here, so the Units view stays
# compared behind a drawer and every link, form and redirect carries it (#156).
module OrgGraphComparison
  extend ActiveSupport::Concern

  included do
    helper_method :comparison_params
  end

  private

  # Dates that make no window are carried as typed, so the next page still
  # shows why.
  #
  # @return [Hash{Symbol => String}] from, to and by, or none when no date is picked
  def comparison_params = comparison_window&.params || params.permit(:from, :to, :by).to_h.compact_blank.symbolize_keys

  # @param unit_id [String, nil] the unit open on the Units view
  # @param path [String, nil] the page the window form returns to; the Units view when nil
  # @return [Hash] the comparison slots for Views::Tenant::OrgGraph::ShowView
  def comparison_slots(unit_id:, path: nil)
    comparison = comparison_window && OrgGraph::DateComparison.new(context: pundit_user, window: comparison_window)
    {
      comparison_bar: Views::Tenant::OrgGraph::ComparisonBar.new(
        comparison:, error: @comparison_error, values: params.permit(:from, :to, :by).to_h, unit_id:,
        openable: openable_retirements(comparison), path:
      ),
      comparison: comparison || OrgGraph::Comparison::NONE
    }
  end

  # Every page that shows the Units view lists these under its tree, so a
  # drawer opened over it keeps them.
  #
  # @param open_id [String, nil] the retired unit whose page this is
  # @return [Views::Tenant::OrgGraph::RetiredRoots]
  def retired_roots(open_id: nil)
    Views::Tenant::OrgGraph::RetiredRoots.new(units: OrgGraph::RetiredUnits.new(policy(:org_graph)).top_level, open_id:)
  end

  def openable_retirements(comparison)
    return Set.new unless comparison

    units = OrgUnit.where(id: comparison.retirements.map(&:unit_id))
    OrgGraph::RetiredUnits.new(policy(:org_graph)).openable(units).to_set(&:id)
  end

  def comparison_window
    return @comparison_window if defined?(@comparison_window)

    @comparison_window = OrgGraph::DateComparison.window(from: params[:from], to: params[:to], by: params[:by])
  rescue OrgGraph::DateComparison::InvalidWindow => e
    @comparison_error = e.message
    @comparison_window = nil
  end
end
