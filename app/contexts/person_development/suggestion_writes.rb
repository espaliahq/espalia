# frozen_string_literal: true

# Runs a suggestion command on a person's development stream.
#
# It refuses a forgotten person first, through
# {PersonDevelopment::ForgottenSubject}: a rationale quotes the feedback, and a
# dismissal can carry a typed reason. The person's row comes before anything
# else, so a command waiting behind an erase holds nothing the job wants. The
# repository refuses again as it opens the stream; the second key share is
# a no-op.
#
# Then an advisory lock per evidence item, so runs and decisions for one
# item never overlap: an edit and its original, or a double "Suggest again".
#
# Two commands for one person write one stream, so the later one to store
# can lose the race even on another evidence item. It retries inside a
# savepoint, keeping the locks it holds.
module PersonDevelopment::SuggestionWrites
  ATTEMPTS = 3

  Forgotten = PersonDevelopment::ForgottenSubject::Forgotten

  # @param person_id [String]
  # @param framework_id [String]
  # @param evidence_ids [Array<String>] the items to lock
  # @param writer [String, nil] the person deciding, held and refused if
  #   forgotten before the subject, as the repository holds a writer
  # @yieldparam aggregate [PersonDevelopment::Aggregate] its events are stored after the block
  # @return [Object] the block's value
  def self.with_aggregate(person_id, framework_id, evidence_ids:, writer: nil)
    attempts = 0
    EvidencePlacementSuggestion.transaction do
      PersonDevelopment::ForgottenSubject.refuse_writer!(writer) if writer && writer != person_id
      PersonDevelopment::ForgottenSubject.refuse!(person_id)
      lock_items(evidence_ids)
      begin
        attempts += 1
        EvidencePlacementSuggestion.transaction(requires_new: true) do
          result = nil
          PersonDevelopment::Repository.new.with_person_development(person_id, framework_id, writer:) do |aggregate|
            result = yield aggregate
          end
          result
        end
      rescue RubyEventStore::WrongExpectedEventVersion
        retry if attempts < ATTEMPTS
        raise
      end
    end
  end

  # Takes this module's locks, in its order, and holds them to the commit. A
  # caller that appends to the stream before running a suggestion command
  # takes them first, or it can deadlock with a placement job that holds an
  # item's lock and waits on that append. It holds the writer before the
  # subject, as every write does. It doesn't refuse a forgotten person, so
  # the caller still authorises first.
  #
  # @param person_id [String]
  # @param evidence_ids [Array<String>]
  # @param writer [String, nil] the person making the change
  # @return [void]
  def self.lock_ahead(person_id, evidence_ids, writer: nil)
    PersonDevelopment::ForgottenSubject.hold(writer) if writer && writer != person_id
    PersonDevelopment::ForgottenSubject.hold(person_id)
    lock_items(evidence_ids)
  end

  def self.lock_items(evidence_ids)
    evidence_ids.uniq.sort.each do |evidence_id|
      EvidencePlacementSuggestion.connection.execute(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", lock_key(evidence_id) ])
      )
    end
  end
  private_class_method :lock_items

  # @param evidence_id [String]
  # @return [String] the advisory lock's key, hashed by Postgres
  def self.lock_key(evidence_id) = "placement-suggestions:#{evidence_id}"
end
