# frozen_string_literal: true

require "zlib"

# Runs one slice of the suite when TEST_SHARD is "index/total", so CI can spread
# a suite across jobs. The index counts from 0, as GitHub's strategy.job-index
# does. It splits by test, not by file: two files hold over a tenth of the system suite.
module TestShard
  FORMAT = %r{\A(\d+)/(\d+)\z}

  # Deals a class's tests round-robin from a per-class offset, so no shard
  # collects every class's remainder.
  #
  # @param methods [Array<String>] the class's runnable methods, in run order
  # @param class_name [String]
  # @param index [Integer] this shard, from 0
  # @param total [Integer] how many shards there are
  # @return [Array<String>] this shard's methods, still in run order
  def self.select(methods, class_name:, index:, total:)
    offset = Zlib.crc32(class_name.to_s)
    kept = methods.sort.select.with_index { |_, position| (position + offset) % total == index }
    methods & kept
  end

  # A shard outside the total would run nothing and pass, so it raises.
  #
  # @param value [String] e.g. "3/12"
  # @return [Hash{Symbol => Integer}] index: and total:
  def self.parse(value)
    index, total = FORMAT.match(value.to_s)&.captures&.map(&:to_i)
    raise ArgumentError, "TEST_SHARD must be index/total with 0 <= index < total, got #{value.inspect}" unless index && index < total

    { index:, total: }
  end

  # Prepended to Minitest::Test's singleton class, so every test class runs only its share.
  module Filter
    # @return [Array<String>] the methods this shard runs
    def runnable_methods
      TestShard.select(super, class_name: name, **CURRENT)
    end
  end
end

if ENV["TEST_SHARD"]
  TestShard::CURRENT = TestShard.parse(ENV["TEST_SHARD"]).freeze
  Minitest::Test.singleton_class.prepend(TestShard::Filter)
end
