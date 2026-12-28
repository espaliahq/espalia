# frozen_string_literal: true

require "test_helper"

class SchemaStepBackTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  class SteppedBack < ActiveSupport::TestCase
    self.use_transactional_tests = false
    include SchemaStepBack

    cattr_accessor :hash_during_test, :stop_in_teardown

    teardown { raise "interrupted before the schema came back" if stop_in_teardown }

    def self.runnable_methods = []

    def test_step_back
      self.class.hash_during_test = SchemaStepBack.metadata[SchemaStepBack::KEY]
      pass
    end
  end

  setup { @held = SchemaStepBack.metadata[SchemaStepBack::KEY] }

  teardown do
    SteppedBack.stop_in_teardown = false
    SchemaStepBack.metadata[SchemaStepBack::KEY] = @held
  end

  should "withdraw the schema hash while the test runs and give it back once teardown has run" do
    assert_equal schema_file_sha1, @held, "this worker's database should start current"

    assert step_back.passed?

    assert_equal SchemaStepBack::WITHDRAWN, SteppedBack.hash_during_test
    assert_equal schema_file_sha1, SchemaStepBack.metadata[SchemaStepBack::KEY]
  end

  should "leave the hash withdrawn when teardown stops before the schema is back, so the next run rebuilds" do
    SteppedBack.stop_in_teardown = true

    refute step_back.passed?

    refute_equal schema_file_sha1, SchemaStepBack.metadata[SchemaStepBack::KEY],
      "a run reuses a database only while this hash matches db/schema.rb"
  end

  private

  def step_back = SteppedBack.new("test_step_back").run

  def schema_file_sha1 = OpenSSL::Digest::SHA1.hexdigest(Rails.root.join("db/schema.rb").read)
end
