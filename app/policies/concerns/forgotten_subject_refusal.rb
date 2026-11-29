# frozen_string_literal: true

# A forgotten person's development record is closed to everyone, admins
# included. Each policy over that record asks this before its own rules, so
# the three can't drift apart on it. The record exposes `person_id`, whether
# it is an assignment, an evidence item or a comment.
module ForgottenSubjectRefusal
  private

  # @return [Boolean] whether the person the record is about has been forgotten
  def subject_forgotten?
    return @subject_forgotten unless @subject_forgotten.nil?

    @subject_forgotten = Person.forgotten.exists?(id: record.person_id)
  end
end
