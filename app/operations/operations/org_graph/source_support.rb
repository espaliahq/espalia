# frozen_string_literal: true

# What the operations that set an Org Graph source share: which providers the
# tenant may choose, and turning the structure aggregate's refusals into
# parameter errors.
module Operations::OrgGraph::SourceSupport
  # Matched by exact class: a subclass, such as FrozenError, is a bug, and its
  # message may carry a record.
  REFUSALS = [ *::OrgGraph::StructureAggregate::REFUSALS, ::OrgGraph::ProviderRefused ].freeze

  # Rescues exactly the classes in REFUSALS, for a `rescue` clause.
  module Refusal
    # @param error [Exception]
    # @return [Boolean] whether the error's class is one of REFUSALS
    def self.===(error) = REFUSALS.include?(error.class)
  end

  private

  # Espalia, or the HRIS the tenant has connected. A fact or level handed to
  # an HRIS nobody connected would never be read.
  def require_provider!(provider)
    return provider if provider == ::OrgGraph::StructureAggregate::ESPALIA

    tenant = ActsAsTenant.current_tenant
    return provider if tenant.hris_config.connected?(tenant) && tenant.hris_config.provider == provider

    raise Operations::Base::ParameterError, "provider: #{provider} is not connected; choose espalia or the connected HRIS"
  end

  def structure = ::OrgGraph::StructureCommandHandler.new(actor: context)

  def refusals
    yield
  rescue Refusal => e
    raise Operations::Base::ParameterError, e.message
  end
end
