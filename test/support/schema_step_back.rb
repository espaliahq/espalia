# frozen_string_literal: true

# A run reuses a test database while its stored schema hash matches
# db/schema.rb, and never reads the tables to check
# (ActiveRecord::Tasks::DatabaseTasks.reconstruct_from_schema). A test that
# migrates back outside a transaction withdraws the hash until its teardown has
# migrated forward again, so a run that stops in between makes the next one
# rebuild the database instead of trusting an old schema.
#
# Include it before the test's own setup and teardown: setups run in order, so
# the hash goes before a setup migrates down, and teardowns run last-defined
# first, so it comes back only after the schema has.
module SchemaStepBack
  extend ActiveSupport::Concern

  KEY = "schema_sha1"
  WITHDRAWN = "withdrawn while a migration test runs"

  included do
    setup do
      @schema_sha1 = SchemaStepBack.metadata[KEY]
      SchemaStepBack.metadata[KEY] = WITHDRAWN
    end

    teardown { SchemaStepBack.metadata[KEY] = @schema_sha1 if @schema_sha1 }
  end

  # @return [ActiveRecord::InternalMetadata] the metadata table of this worker's database
  def self.metadata
    ActiveRecord::Base.connection_pool.internal_metadata
  end
end
