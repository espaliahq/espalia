# frozen_string_literal: true

# Prepended on ActionDispatch::DebugExceptions so its entry for an unhandled request error names the
# error and each cause through ErrorReportLog.describe. The source excerpt and the trace stay.
# Overrides a private Rails method; test/initializers/error_log_lines_test.rb fails when Rails changes it.
module ErrorReportLog::RequestLines
  private

  def compose_exception_message(wrapper)
    name = label(wrapper)
    lines = [ "  " ]
    if wrapper.has_cause?
      lines << name
      wrapper.wrapped_causes.each { lines << "Caused by: #{label(it)}" }
      lines << "\nInformation for: #{name}:"
    else
      lines << "#{name}:"
    end
    lines.concat(wrapper.annotated_source_code) << "  "
    lines.concat(wrapper.exception_trace)
    wrapper.wrapped_causes.each do |cause|
      lines << "\nInformation for cause: #{label(cause)}:"
      lines.concat(cause.annotated_source_code) << "  "
      lines.concat(cause.exception_trace)
    end
    lines
  end

  # Rails swaps a SyntaxError for a proxy, and records the class it replaced.
  def label(wrapper) = ErrorReportLog.describe(wrapper.exception, name: wrapper.exception_class_name)
end
