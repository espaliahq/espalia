# frozen_string_literal: true

# What the unit and person drawers share (#136): one way to run a write and
# come back to the drawer, the date carried across the redirect, and the
# allocation parse. The including concern supplies `drawer_path`.
module OrgGraphDrawer
  extend ActiveSupport::Concern
  include PlainParam

  # SourceSupport::Refusal matches by exact class, so a subclass such as FrozenError
  # surfaces as the bug it is. The other two rescue their subclasses too.
  FAILURES = [ OrgGraph::Authorization::Refused, Operations::Base::ParameterError,
               Operations::OrgGraph::SourceSupport::Refusal ].freeze

  private

  # Who may open the Units view. A structure rebuild replays the units' owners,
  # so an owner reads refused meanwhile: a refusal is asked again under the
  # guard, which turns it into the rebuild's message. The policy is built
  # afresh there, so the action reads the owners the retry read.
  def authorize_units!
    authorize :org_graph, :show_units?
  rescue Pundit::NotAuthorizedError
    pundit_reset!
    structure_read { authorize :org_graph, :show_units? }
  end

  # Uncached, so a read this request made during a rebuild doesn't answer here.
  def structure_read(&)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Structure::PROJECTION_NAME) { ActiveRecord::Base.uncached(&) }
  end

  # Runs one or more operations, then returns to the drawer.
  #
  # @param notice [String, Proc] the notice, or one built from what the block returns
  # @yield calls the operations; an error stops at the first failure
  def write(notice:, status: :found)
    result = yield
    redirect_to drawer_path, status:, notice: notice.respond_to?(:call) ? notice.call(result) : notice
  rescue *FAILURES => e
    redirect_to drawer_path, status:, flash: { drawer_alert: readable(e.message) }
  end

  def readable(message) = message.upcase_first

  # The date a change takes effect, kept across the redirect so a run of
  # changes back-dated to one day needs choosing once.
  def effective_on = plain_param(:effective_on)

  # The `on` a drawer path carries: none for today.
  def drawer_on = (effective_on unless effective_on == Tenant.today.iso8601)

  # The raw value, so the operation refuses one that isn't a date rather than
  # the write quietly taking today.
  def with_date(attrs) = params[:effective_on].presence.then { it ? attrs.merge(effective_on: it) : attrs }

  # The form asks for a percentage; the Org Graph stores a fraction.
  def allocation
    percent = params[:allocation].presence or return
    Float(percent) / 100
  rescue ArgumentError, TypeError
    raise Operations::Base::ParameterError, "Allocation must be a number, got #{percent.inspect}"
  end
end
