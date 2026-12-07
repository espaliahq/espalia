# frozen_string_literal: true

# Writes a reporting manager onto a person's PersonDevelopment stream through
# the command handler, as the HRIS feed does, so the stream and its projected
# row agree.
module RecordedManagerHelpers
  # @param manager [Person, nil] nil records that the person has no manager
  def record_manager(person, framework_id, manager)
    handler = PersonDevelopment::CommandHandler.new
    ActsAsTenant.with_tenant(person.tenant) do
      if manager
        handler.record_reporting_manager(person.id, framework_id, manager.id)
      else
        handler.record_reporting_manager(person.id, framework_id, SecureRandom.uuid_v7)
        handler.clear_reporting_manager(person.id, framework_id)
      end
    end
  end
end
