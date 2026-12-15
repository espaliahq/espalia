# frozen_string_literal: true

# Writes each error reported to Rails.error as one log line: its class, where it came from and the
# ids it was reported with. Never its message, params or a record, as any of them can carry a name,
# an email, pay or evidence text.
class ErrorReportLog
  ID_KEY = /_ids?\z/
  ID_VALUE = /\A(?:\d+|\h{8}-\h{4}-\h{4}-\h{4}-\h{12})\z/
  CLASS_NAME = /\A[A-Z]\w*(?:::[A-Z]\w*)*\z/
  NAMED_BY_CLASS = %w[job controller].freeze
  LEVELS = { error: :error, warning: :warn, info: :info }.freeze

  # @param error [Exception]
  # @param severity [Symbol]
  # @param context [Hash]
  # @return [void]
  def report(error, handled:, severity:, context:, source: nil)
    fields = [ "class=#{error.class.name}", "location=#{location(error)}", "severity=#{severity}", "handled=#{handled}" ]
    Rails.logger.public_send(LEVELS.fetch(severity, :error), "[error_report] #{(fields + ids(context)).join(' ')}")
  rescue StandardError => e
    Rails.logger.error("[error_report] could not log a #{error.class.name}: #{e.class.name}")
  end

  private

  def location(error)
    frame = Rails.backtrace_cleaner.clean(error.backtrace || []).first || error.backtrace&.first
    frame.to_s[/\A[^:]+:\d+/] || "unknown"
  end

  def ids(context)
    context.filter_map do |key, value|
      if key.to_s.match?(ID_KEY)
        values = Array(value).map(&:to_s)
        "#{key}=#{values.join(',')}" if values.any? && values.all? { it.match?(ID_VALUE) }
      elsif NAMED_BY_CLASS.include?(key.to_s)
        "#{key}=#{class_name(value)}" if class_name(value)
      end
    end
  end

  def class_name(value)
    name = value.is_a?(String) ? value : value.class.name
    name if name&.match?(CLASS_NAME)
  end
end
