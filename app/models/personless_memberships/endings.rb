# frozen_string_literal: true

# The memberships one save ends, held back until it has written every
# address, then ended in a single pass that takes each tenant's grants lock in
# tenant id order. Two saves that share tenants then wait on each other rather
# than deadlock, and nothing writes an address while holding a grants lock.
#
# @example
#   User.transaction do
#     endings = PersonlessMemberships::Endings.new
#     login.replace_credentials!(email: new_address, endings:)
#     endings.run!
#   end
class PersonlessMemberships::Endings
  def initialize
    @steps = Hash.new { |steps, tenant| steps[tenant] = [] }
  end

  # Runs the block under that tenant's turn in the pass.
  #
  # @param tenant [Tenant]
  # @yieldparam memberships [PersonlessMemberships] for that tenant
  # @return [self]
  def add(tenant, &step)
    @steps[tenant] << step
    self
  end

  # Ends, in each tenant where the login has a membership with no person, the
  # ones a leaver there holding its old address still refuses, read again
  # under the lock, and ties the rest to the person there who holds it.
  #
  # @param login_id [String]
  # @param from [String] the address the login moved off
  # @param tenants [Array<Tenant>]
  # @return [self]
  def refused(login_id, from, tenants)
    tenants.each do |tenant|
      add(tenant) do
        it.end_refused!(login_id, from)
        it.tie_moved!(login_id, from)
      end
    end
    self
  end

  # @return [void]
  # @raise [User::NoTransaction] outside a transaction
  def run!
    steps, @steps = @steps, Hash.new { |all, tenant| all[tenant] = [] }
    steps.sort_by { |tenant, _| tenant.id }.each do |tenant, held|
      memberships = PersonlessMemberships.new(tenant)
      held.each { it.call(memberships) }
    end
  end
end
