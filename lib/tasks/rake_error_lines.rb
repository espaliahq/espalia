# frozen_string_literal: true

# Rake prints the error that stops a task by its class, with its message as Ruby shows it only while
# config.x.log_error_messages is on (a refusal's fixed line while it is off), and the project's own frames (db/, bin/ and script/ as well as those Rails'
# cleaner keeps), or the frame that raised it when there are none. Rake still exits non-zero.
# Lives under lib/tasks, which Zeitwerk ignores, because the Rakefile loads it before Rails has initialised.
# The Rakefile requires config/application first, which sets Rails.root, so project frames always have a root.
module RakeErrorLines
  # @param ex [Exception]
  # @return [void]
  def display_exception_message_details(ex)
    trace described(ex)
  end

  # @param ex [Exception]
  # @return [void]
  def display_exception_backtrace(ex)
    return super if options.backtrace

    backtrace = Array(ex.backtrace)
    frames = project_frames(backtrace).presence || backtrace.first(1)
    trace frames.join("\n") if frames.any?
  end

  private

  def project_frames(backtrace)
    root = "#{Rails.root}/"
    backtrace.filter_map do |line|
      next line.delete_prefix(root) if project_file?(line, root)

      Rails.backtrace_cleaner.clean([ line ]).first
    end
  end

  def project_file?(line, root)
    line.start_with?(root) && !line.start_with?("#{root}vendor/") && Gem.path.none? { line.start_with?(it) }
  end

  # A task without :environment never sets up the autoloader, so ErrorReportLog is loaded by hand; rake exits next.
  def described(ex)
    require_relative "../error_report_log" unless defined?(ErrorReportLog)
    message = ErrorReportLog.detailed_message_of(ex)
    message ? "#{ex.class.name}: #{message}" : ErrorReportLog.describe(ex)
  end
end
