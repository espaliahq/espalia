# frozen_string_literal: true

# The global admin audit is about the flag that makes an account an admin in
# every tenant, so only an account holding that flag may read it. A tenant
# admin may not: the rows belong to no tenant.
class GlobalAdminChangePolicy < ApplicationPolicy
  # @return [Boolean] whether the viewer may read the global admin audit
  def index? = user&.global_admin? || false
end
