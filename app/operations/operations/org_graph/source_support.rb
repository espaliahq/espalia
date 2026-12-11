# frozen_string_literal: true

# What the operations that set an Org Graph source share: which providers the
# tenant may choose, and turning the structure aggregate's refusals into
# parameter errors.
module Operations::OrgGraph::SourceSupport
  # Exact classes only: a subclass such as FrozenError is a bug, and may carry a record.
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

  # Refuses, before anything is written, an HRIS field the catalogue lacks or
  # {Hris::Field#selectable?} turns down. Reads the catalogue only, never a value.
  #
  # @param parameter [String] the parameter the fields came in, for the message
  # @param field_ids [Array<String>] each as {#field_path} gives it
  # @raise [Operations::Base::ParameterError]
  def require_selectable_fields!(parameter, field_ids)
    field_ids = field_ids.map { field_path(it) }.compact_blank
    return if field_ids.empty?

    adapter = Hris::BaseAdapter.for(ActsAsTenant.current_tenant)
    field_ids.each { adapter.selectable_field!(it) }
  rescue Hris::FieldRefused => e
    raise Operations::Base::ParameterError, "#{parameter}: #{e.message}"
  rescue Hris::Hibob::Errors::AuthenticationError
    raise Operations::Base::ParameterError, "The HRIS refused the stored credentials, so #{parameter} can't be checked."
  rescue Hris::Hibob::Errors::Error
    raise Operations::Base::ParameterError, "The HRIS's field list can't be read just now, so #{parameter} can't be checked. Try again in a minute."
  end

  # The path as it is both checked and stored, so the two can't differ.
  #
  # @param value [Object] a path as the caller sent it
  # @return [String]
  def field_path(value) = value.to_s.strip

  def structure = ::OrgGraph::StructureCommandHandler.new(actor: context)

  def refusals
    yield
  rescue Refusal => e
    raise Operations::Base::ParameterError, e.message
  end
end
