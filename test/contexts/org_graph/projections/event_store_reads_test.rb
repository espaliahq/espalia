# frozen_string_literal: true

require "test_helper"

class OrgGraph::Projections::EventStoreReadsTest < ActiveSupport::TestCase
  READERS = (Dir[Rails.root.join("app/contexts/org_graph/projections/**/*.rb")] +
             %w[app/contexts/org_graph/membership_fold.rb app/read_models/org_leaver.rb].map { Rails.root.join(it).to_s }).freeze

  should "read the event store through the replay's, never the app's directly" do
    direct = READERS.select { File.read(it).include?("Rails.configuration.event_store") }

    assert_empty direct.map { Pathname(it).relative_path_from(Rails.root).to_s },
                 "Read Projections::Replayer.event_store, so a replay from another store folds that store's events"
  end
end
