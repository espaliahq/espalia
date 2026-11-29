# frozen_string_literal: true

# A framework explorer stream, named by tenant and framework. Subclasses name
# the {FrameworkPolicy} rule a listener must pass.
class Live::FrameworkChannel < Live::TenantChannel
  private

  def part_count = 2

  def permitted?(context, framework_id)
    framework = FrameworkState::Framework.find_by(framework_id:)
    framework.present? && FrameworkPolicy.new(context, framework).public_send(self.class::RULE)
  end
end
