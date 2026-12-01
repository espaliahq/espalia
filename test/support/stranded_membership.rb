# frozen_string_literal: true

# Retires a unit without the handler that closes its memberships, leaving
# them open in a retired unit, as a membership write that raced a retire
# once did.
module StrandedMembership
  # Skips the retire handler on the thread that set the flag.
  module HeldOffHandler
    def call(event)
      super unless Thread.current[:stranded_membership_hold_off]
    end
  end
  OrgGraph::SyncHandlers::RetiredUnitMemberships.prepend(HeldOffHandler)

  private

  def without_the_retire_handler
    Thread.current[:stranded_membership_hold_off] = true
    yield
  ensure
    Thread.current[:stranded_membership_hold_off] = nil
  end
end
