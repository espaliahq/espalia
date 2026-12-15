# frozen_string_literal: true

# Writes each error reported to Rails.error as one log line: its class, where it came from and the
# record ids it was reported with. Never its message, params or a record, as any of them can carry a name,
# an email, pay or evidence text.
class ErrorReportLog
  ID_KEY = /_ids?\z/
  OUTSIDE_ID_KEY = /external|hris/
  ID_VALUE = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
  NAMED_BY_CLASS = %w[job controller].freeze
  LEVELS = { error: :error, warning: :warn, info: :info }.freeze

  # @param error [Exception]
  # @param handled [Boolean]
  # @param severity [Symbol]
  # @param context [Hash]
  # @param source [String, nil]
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
