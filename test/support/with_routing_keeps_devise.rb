# frozen_string_literal: true

# A devise_for inside with_routing replaces Devise.mappings for the whole process, and with_routing
# puts back only the routes. A Google sign-in failure later in that worker then reached Devise's own
# callbacks controller, which no tenant-free action lists, and was refused (#1264).
module WithRoutingKeepsDevise
  # @yieldparam set [ActionDispatch::Routing::RouteSet] the routes drawn for the block
  # @return [void]
  def with_routing(&)
    mappings = Devise.mappings.dup
    super
  ensure
    Devise.mappings.replace(mappings)
  end
end

ActionDispatch::IntegrationTest.prepend(WithRoutingKeepsDevise)
ActionController::TestCase.prepend(WithRoutingKeepsDevise)
