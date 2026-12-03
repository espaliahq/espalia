# frozen_string_literal: true

# The person recorded as the assessee's reporting manager in a framework
# rates them there, so they read what the rating rests on: the comments and
# evidence, wherever someone in the assessee's line reads them. It grants
# reads only; posting stays with each policy's own rules.
module RecordedRaterRead
  # @param viewer [Person, nil]
  # @param person_id [String] the assessee
  # @param framework_id [String, nil]
  # @return [Boolean] whether the viewer, still employed, is the assessee's
  #   recorded reporting manager in the framework
  def self.reads?(viewer, person_id, framework_id)
    return false unless viewer&.status == "active" && framework_id

    RecordedReportingManager.manager_id_for(person_id, framework_id) == viewer.id
  end

  private

  # The record exposes `person_id` and `framework_id`, whether it is an
  # assignment, an evidence item or a comment.
  def recorded_rater?
    record.respond_to?(:framework_id) && RecordedRaterRead.reads?(person, record.person_id, record.framework_id)
  end
end
