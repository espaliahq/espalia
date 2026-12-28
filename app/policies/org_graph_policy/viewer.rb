# frozen_string_literal: true

# What the Units view shows its viewer beyond the units themselves, resolved
# from {OrgGraphPolicy} so the views only read flags. An admin sees it in the
# admin shell; anyone else {OrgGraphPolicy#show_units?} admits, in the app's.
# Stale facts and the organisation's activity are for admins and editors;
# people's drawers also open for their managers
# ([#632](https://github.com/espaliahq/espalia/issues/632)).
class OrgGraphPolicy::Viewer
  # @param policy [OrgGraphPolicy]
  def initialize(policy)
    @policy = policy
    @admin = policy.tenant_admin?
    @settings = policy.edit_settings?
    @editor = policy.edit_structure?
    @create_top = policy.create_unit?(nil)
  end

  # @return [Boolean] whether the view sits in the admin shell
  def admin? = @admin

  # @return [Boolean] whether the Settings button shows
  def settings? = @settings

  # @return [Boolean] whether titles, allocations and the organisation's activity show
  def editor? = @editor

  # @return [Boolean] whether the New unit button shows, for a unit at the top
  def create_top? = @create_top

  # @param person [Person]
  # @return [Boolean] whether the person's name opens their drawer
  def person?(person) = @policy.show_person?(person)
end
