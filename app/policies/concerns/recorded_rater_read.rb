# frozen_string_literal: true

# The person recorded as the assessee's reporting manager in a framework
# rates them there, so they read what the rating rests on: the comments and
# evidence. It grants reads only; posting stays with the policy's own rules.
# The record exposes `person_id` and `framework_id`, whether it is an
# assignment, an evidence item or a comment.
module RecordedRaterRead
  private

  # @return [Boolean] whether the viewer, still employed, is the assessee's
  #   recorded reporting manager in the record's framework
  def recorded_rater?
    return false unless person&.status == "active"
    return false unless record.respond_to?(:framework_id) && record.framework_id

    RecordedReportingManager.manager_id_for(record.person_id, record.framework_id) == person.id
  end
end
