# frozen_string_literal: true

# An opaque cursor for a list walked in sections, each in a fixed key order.
# It holds a position and nothing else, and is not signed: every page queries
# the caller's own scope again, so a well-formed cursor someone else made, or
# edited, only moves where the walk starts. One that is not well formed is
# refused.
class Operations::KeysetCursor
  # The section the last row came from, and that row's sort key.
  Position = Data.define(:section, :key)

  REFUSAL = "cursor is not one this list can read"
  UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  # @param section [String]
  # @param key [Array<String>] the last row's sort key, as strings, ending in its uuid
  # @return [String]
  def self.encode(section, key)
    Base64.urlsafe_encode64(JSON.generate([ section, *key ]), padding: false)
  end

  # @param cursor [String, nil]
  # @param sections [Hash{String => Integer}] each section and the length of its key
  # @return [Position, nil] nil when no cursor was given
  # @raise [Operations::Base::ParameterError] when the cursor is not in the shape {.encode} makes for these sections
  def self.decode(cursor, sections:)
    return nil if cursor.nil? || cursor == ""

    section, *key = JSON.parse(Base64.urlsafe_decode64(cursor.to_s))
    unless sections[section] == key.size && key.all? { storable?(it) } && key.last.match?(UUID)
      raise Operations::Base::ParameterError, REFUSAL
    end

    Position.new(section:, key:)
  rescue ArgumentError, JSON::ParserError, NoMethodError, TypeError
    raise Operations::Base::ParameterError, REFUSAL
  end

  # @param time [Time]
  # @return [String] the time to the microsecond, as the database keeps it
  def self.time_key(time) = time.utc.iso8601(6)

  # @param value [String]
  # @return [Time]
  # @raise [Operations::Base::ParameterError] when the value is not a time
  def self.parse_time(value)
    time = Time.iso8601(value)
    raise Operations::Base::ParameterError, REFUSAL unless (1..9999).cover?(time.utc.year)

    time
  rescue ArgumentError
    raise Operations::Base::ParameterError, REFUSAL
  end

  # Postgres text holds neither a NUL nor bytes that are not UTF-8.
  def self.storable?(part) = part.is_a?(String) && part.valid_encoding? && !part.include?("\0")
  private_class_method :storable?
end
