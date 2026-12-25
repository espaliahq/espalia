# frozen_string_literal: true

# Histories no command writes now but older person streams may hold, built
# from their events so the fold that reads them stays pinned.
module OlderOrgGraphStreams
  # Appends a leaving dated before the latest return, which a leaving can no
  # longer be (see OrgGraph::PersonAggregate#refuse_early_leaving!).
  #
  # @param person_id [String]
  # @param effective_on [Date, String]
  # @param provider [String]
  def append_leaving_only_older_streams_hold(person_id, effective_on:, provider: "espalia")
    OrgGraph::Repository.new.with_person(person_id) do |person|
      person.apply(OrgGraph::Events::PersonLeft.new(data: { person_id:, provider:, effective_on: effective_on.to_s }))
    end
  end
end
