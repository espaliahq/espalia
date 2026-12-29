# frozen_string_literal: true

# Records the requests the app server handles after a guarded click, so a
# failed click's timeline can say which request carried the flash and which
# response wrote the session back without it (#241). The session lives in a
# cookie, so a request that began before a write and ends after it can hand
# the browser its older copy. Records no cookie value, no flash text and no
# person: only whether each cookie held a flash.
class RequestTrace
  Entry = Struct.new(:seq, :verb, :action, :request_id, :status, :started_at, :finished_at,
                     :flash_in, :read_flash, :wrote, keyword_init: true)

  SKIPPED_PATHS = %r{\A/(assets|cable)(/|\z)}
  MAX_ENTRIES = 100

  @lock = Mutex.new
  @entries = []
  @next_seq = 1
  @armed = false

  class << self
    # Starts a fresh record, keeping the requests still in flight: one that
    # began before the click can be the one that writes an older session.
    #
    # @return [void]
    def arm!
      @lock.synchronize do
        @entries = in_flight
        @entries.each.with_index(1) { |entry, seq| entry.seq = seq }
        @next_seq = @entries.size + 1
        @armed = true
      end
    end

    # @return [Array<Array(Integer, String)>] the record's [ms, event] pairs, on SignalTimeline's clock
    def marks
      describe(@lock.synchronize { @armed ? @entries.map(&:dup) : [] })
    end

    # @param entries [Array<Entry>]
    # @return [Array<Array(Integer, String)>]
    def describe(entries)
      writes = entries.select { |e| e.wrote && e.finished_at }
      entries.flat_map do |entry|
        marks = [ [ entry.started_at.round, "request #{entry.seq} started: #{entry.verb} #{entry.action}" ] ]
        next marks unless entry.finished_at

        marks << [ entry.finished_at.round, finished_line(entry, writes) ]
      end
    end

    # Records every request, armed or not, so one in flight at the click is
    # known; before the first arm it keeps only those in flight, and after it
    # drops the oldest finished request past MAX_ENTRIES.
    #
    # @param env [Hash]
    # @return [Entry]
    def start(env)
      @lock.synchronize do
        @entries = in_flight unless @armed
        entry = Entry.new(seq: @next_seq, verb: env["REQUEST_METHOD"], action: "(not routed)", started_at: precise_now)
        @next_seq += 1
        @entries << entry
        oldest_finished = @entries.index(&:finished_at)
        @entries.delete_at(oldest_finished) if @entries.size > MAX_ENTRIES && oldest_finished
        entry
      end
    end

    # @param entry [Entry]
    # @return [void]
    def finish(entry, **facts)
      @lock.synchronize do
        entry.finished_at = precise_now
        facts.each { |name, value| entry[name] = value }
      end
    end

    private

    def in_flight = @entries.reject(&:finished_at)

    # SignalTimeline's clock, unrounded, so two requests in one millisecond
    # still order.
    def precise_now = Time.now.to_f * 1000

    def finished_line(entry, writes)
      line = "request #{entry.seq} finished #{entry.status}: #{entry.verb} #{entry.action}, id #{entry.request_id || 'none'}; " \
             "flash in its cookie: #{yes_no(entry.flash_in)}; loaded it: #{yes_no(entry.read_flash)}; " \
             "wrote the session: #{wrote_phrase(entry.wrote)}"
      return line unless entry.wrote

      overtaken = writes.select { |w| w.seq != entry.seq && entry.started_at < w.finished_at && entry.finished_at > w.finished_at }
      overtaken.empty? ? line : "#{line} (began before request #{overtaken.map(&:seq).join(', ')} wrote the session, and wrote it again after)"
    end

    def yes_no(value) = value ? "yes" : "no"

    def wrote_phrase(wrote)
      case wrote
      when :with_flash then "yes, with a flash"
      when :without_flash then "yes, without a flash"
      else "no"
      end
    end
  end

  # @param app [#call]
  def initialize(app)
    @app = app
  end

  # @param env [Hash]
  # @return [Array] the app's response
  def call(env)
    return @app.call(env) if env["PATH_INFO"].to_s.match?(SKIPPED_PATHS)

    entry = self.class.start(env)
    flash_in = flash_in?(env["HTTP_COOKIE"])
    status, headers, body = @app.call(env)
    self.class.finish(entry, **outcome(env, status, headers, flash_in), flash_in:)
    [ status, headers, body ]
  rescue Exception # rubocop:disable Lint/RescueException -- finish the entry whatever the app raised, then re-raise
    self.class.finish(entry, **outcome(env, "(raised)", {}, flash_in), flash_in:) if entry && entry.finished_at.nil?
    raise
  end

  private

  def outcome(env, status, headers, flash_in)
    params = env["action_dispatch.request.path_parameters"] || {}
    {
      status:,
      action: params[:controller] ? "#{params[:controller]}##{params[:action]}" : "(not routed)",
      request_id: env["action_dispatch.request_id"],
      read_flash: flash_in && env.key?("action_dispatch.request.flash_hash"),
      wrote: written_session(headers)
    }
  rescue StandardError
    { status:, action: "(could not be read)" }
  end

  def written_session(headers)
    cookie = Array(headers["set-cookie"]).flat_map { it.to_s.split("\n") }.find { it.start_with?("#{session_key}=") }
    return unless cookie

    flash_in?(cookie.split(";").first) ? :with_flash : :without_flash
  end

  def flash_in?(cookie_header)
    return false if cookie_header.blank?

    env = Rails.application.env_config.merge("HTTP_COOKIE" => cookie_header)
    session = ActionDispatch::Request.new(env).cookie_jar.signed_or_encrypted[session_key]
    session.is_a?(Hash) && session.dig("flash", "flashes").present?
  rescue StandardError
    false
  end

  def session_key = Rails.application.config.session_options[:key]
end
