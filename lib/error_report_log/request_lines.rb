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
    lines.concat(trace(wrapper))
    wrapper.wrapped_causes.each do |cause|
      lines << "\nInformation for cause: #{label(cause)}:"
      lines.concat(cause.annotated_source_code) << "  "
      lines.concat(trace(cause))
    end
    lines
  end

  # Rails swaps a SyntaxError for a proxy. A template error swaps its cause before the wrapper sees it, so
  # the wrapper records the proxy's class; the proxied error holds the real one.
  def label(wrapper)
    error = wrapper.exception
    name = ActiveSupport::SyntaxErrorProxy === error ? error.__getobj__.class.name : wrapper.exception_class_name
    ErrorReportLog.describe(error, name:)
  end

  # The proxy also reads each line of the message that names a file into the trace. The error's own
  # backtrace holds none of the message, so it stands in while the message is left out, led by the
  # place the parser found the error.
  def trace(wrapper)
    proxy = syntax_error_proxy(wrapper.exception)
    return wrapper.exception_trace unless proxy && !ErrorReportLog.message_of(proxy)

    error = proxy.__getobj__
    backtrace = error.backtrace || []
    location = syntax_error_location(error)
    cleaner = wrapper.backtrace_cleaner
    return [ *location, *backtrace ] unless cleaner

    # The location leads whatever the silencers say, and the frames fall back to the noise on their own.
    [ *cleaner.clean(Array(location), :all), *(cleaner.clean(backtrace, :silent).presence || cleaner.clean(backtrace, :noise)) ]
  end

  # The parser sets the path. The message gives only the line number, and only from a line naming that path.
  # The message quotes the source as found and the path keeps the encoding it was given, so both are read as UTF-8.
  def syntax_error_location(error)
    path = utf8(error.path) or return
    line = utf8(error.message)[/^#{Regexp.escape(path)}:(\d+)(?=:|$)/, 1]
    line ? "#{path}:#{line}" : path
  end

  def utf8(text) = text&.dup&.force_encoding(Encoding::UTF_8)&.scrub

  # A template error takes its backtrace from its cause, so a SyntaxError behind one fills its trace too.
  def syntax_error_proxy(error)
    error = error.cause if ActionView::Template::Error === error
    error if ActiveSupport::SyntaxErrorProxy === error
  end
end
