# frozen_string_literal: true

# Writes each error reported to Rails.error as one log line: its class, where it came from, the record ids
# it was reported with and, when config.x.log_error_messages is on, its message. Never params or a record.
class ErrorReportLog
  ID_KEY = /_ids?\z/
  OUTSIDE_ID_KEY = /external|hris/
  ID_VALUE = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  NAMED_BY_CLASS = %w[job controller].freeze
  LEVELS = { error: :error, warning: :warn, info: :info }.freeze
  # A line break or other control character in a message would end the log line or forge the next one.
  LINE_BREAKING = /[[:cntrl:]\u2028\u2029]+/
  # What a message could use to rewrite the terminal it is printed to. A line break is kept, then indented.
  TERMINAL_CONTROL = /[[:cntrl:]&&[^\n\t]]+/
  # Nothing else bounds what a client sends, so a line that quotes it stops here.
  CLIENT_TEXT_LIMIT = 300

  # An error an operator is shown as a refusal. Its REFUSAL is fixed text that names no record and no value, so
  # it stands in for the message while config.x.log_error_messages is off.
  module Refusal
    # @return [String] what was refused, with no values
    def refusal = self.class::REFUSAL
  end

  # The one way an error's message reaches a log line.
  #
  # @param error [Exception]
  # @param name [String] the class to name, when a wrapper stands in for the error
  # @return [String] the error's class, followed by its message when config.x.log_error_messages is on, or by a
  #   {Refusal}'s fixed line when it is off
  def self.describe(error, name: error.class.name)
    message = message_of(error) || refusal_of(error)
    message ? "#{name}: #{message}" : name
  end

  # @param error [Exception]
  # @return [String, nil] the message on one line, or nil when config.x.log_error_messages is off or it is blank
  def self.message_of(error)
    text_of(error.message) if Rails.configuration.x.log_error_messages
  rescue StandardError
    nil
  end

  # @param error [Exception]
  # @return [String, nil] a {Refusal}'s fixed line, or nil for any other error
  def self.refusal_of(error)
    error.refusal if error.is_a?(Refusal)
  rescue StandardError
    nil
  end

  # @param error [Exception]
  # @return [String, nil] the message as Ruby shows it, with did_you_mean's suggestions but not the class Ruby
  #   adds, for rake's output rather than a log line: each line after the first is indented, as a deploy log keeps
  #   rake's output and a message must not pass for a line of its own. Nil when config.x.log_error_messages is off,
  #   it is blank or it cannot be read
  def self.detailed_message_of(error)
    return unless message_of(error)

    detailed = error.detailed_message(highlight: false).to_s.sub(/ \(#{Regexp.escape(error.class.name.to_s)}\)$/, "")
    detailed.gsub(TERMINAL_CONTROL, " ").gsub(/[\u2028\u2029]/, "\n").strip.gsub("\n", "\n  ").presence
  rescue StandardError
    nil
  end

  # @param text [#to_s] a message that reached the log without its error
  # @return [String, nil] the text on one line, or nil when config.x.log_error_messages is off, it is blank
  #   or it cannot be read
  def self.text_of(text)
    return unless Rails.configuration.x.log_error_messages

    text.to_s.gsub(LINE_BREAKING, " ").strip.presence
  rescue StandardError
    nil
  end

  # @param error [Exception]
  # @return [String] the app file and line that raised it, else the first frame, else "unknown"
  def self.location_of(error)
    frame = Rails.backtrace_cleaner.clean(error.backtrace || []).first || error.backtrace&.first
    frame.to_s[/\A[^:]+:\d+/] || "unknown"
  end

  # @param text [String, nil] a line that quotes text a client sent; nil names an anonymous error class
  # @return [String] the text, cut at CLIENT_TEXT_LIMIT characters
  def self.capped(text) = text.to_s.truncate(CLIENT_TEXT_LIMIT)

  # @param error [Exception]
  # @param handled [Boolean]
  # @param severity [Symbol]
  # @param context [Hash]
  # @param source [String, nil]
  # @return [void]
  def report(error, handled:, severity:, context:, source: nil)
    fields = [ "class=#{error.class.name}", "location=#{self.class.location_of(error)}", "severity=#{severity}", "handled=#{handled}" ]
    fields += ids(context)
    message = self.class.message_of(error)
    fields << "message=#{JSON.generate(message)}" if message
    Rails.logger.public_send(LEVELS.fetch(severity, :error), "[error_report] #{fields.join(' ')}")
  rescue StandardError => e
    Rails.logger.error("[error_report] could not log a #{error.class.name}: #{e.class.name}")
  end

  private

  def ids(context)
    context.filter_map do |key, value|
      if record_id_key?(key)
        values = value.is_a?(Array) ? value : [ value ]
        "#{key}=#{values.join(',')}" if values.any? && values.all? { it.is_a?(String) && it.match?(ID_VALUE) }
      elsif NAMED_BY_CLASS.include?(key.to_s)
        "#{key}=#{class_name(value)}" if class_name(value)
      end
    end
  end

  def record_id_key?(key)
    key.to_s.match?(ID_KEY) && !key.to_s.match?(OUTSIDE_ID_KEY)
  end

  def class_name(value)
    return value.class.name unless value.is_a?(String)

    value if value.safe_constantize.is_a?(Class)
  end
end
