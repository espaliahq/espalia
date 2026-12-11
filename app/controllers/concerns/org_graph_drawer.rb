# frozen_string_literal: true

# What the unit and person drawers share (#136): one way to run a write and
# come back to the drawer, the date carried across the redirect, and the
# allocation parse. The including concern supplies `drawer_path`.
module OrgGraphDrawer
  extend ActiveSupport::Concern
  include PlainParam

  # Guards match by exact class, so a subclass such as FrozenError surfaces as the bug it is.
  FAILURES = [ OrgGraph::Authorization::Refused, Operations::Base::ParameterError,
               Operations::OrgGraph::SourceSupport::Refusal ].freeze

  # A guard that names its provider by key; a label already given ("HiBob") isn't one.
  PROVIDER_KEY = /\A(#{Regexp.union(*HrisConfig::PROVIDERS, OrgGraph::StructureAggregate::ESPALIA)}) supplies/
  private_constant :PROVIDER_KEY

  private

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

  # A provider guard names the provider by its key ("hibob supplies this unit").
  def readable(message)
    message.sub(PROVIDER_KEY) { "#{HrisConfig.provider_label(Regexp.last_match(1))} supplies" }.upcase_first
  end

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
