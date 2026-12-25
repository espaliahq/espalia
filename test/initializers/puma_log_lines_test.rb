# frozen_string_literal: true

require "test_helper"
require "puma/server"

class PumaLogLinesTest < ActiveSupport::TestCase
  include LogErrorMessages

  SECRET = "fixturesecret0042"
  PUMA_LIB = File.join(Gem.loaded_specs.fetch("puma").full_gem_path, "lib")
  # Each override copies the Puma method it replaces, and the rest decide what reaches those lines, so a
  # change to one must be read before it is re-pinned.
  PINNED = {
    "puma/error_logger.rb#info" => "f908aeeaac3874c9",
    "puma/error_logger.rb#debug" => "f9d672ae1d000c4a",
    "puma/error_logger.rb#title" => "cb3165218aac5317",
    "puma/log_writer.rb#error" => "6a75d6447c5f3841",
    "puma/log_writer.rb#unknown_error" => "120076bf2f2da677",
    "puma/log_writer.rb#parse_error" => "04ef88ed8318abcc",
    "puma/log_writer.rb#ssl_error" => "4da5c9d796be9416",
    "puma/log_writer.rb#debug_error" => "987bc250528e6ade"
  }.freeze
  MALFORMED = {
    method: "#{SECRET}\u0001 / HTTP/1.1\r\nHost: example.test\r\n\r\n",
    unsupported_method: "#{SECRET.upcase} / HTTP/1.1\r\nHost: example.test\r\n\r\n",
    path: "GET /#{SECRET}\u0001 HTTP/1.1\r\nHost: example.test\r\n\r\n",
    query: "GET /a?#{SECRET} HTTP/1.1\r\nHost: example.test\r\nContent-Length: x\r\n\r\n",
    protocol: "GET / HTTP/#{SECRET}\r\nHost: example.test\r\n\r\n",
    headers: "GET / HTTP/1.1\r\nHost: example.test\r\nCookie #{SECRET}\r\n\r\n",
    transfer_encoding: "POST / HTTP/1.1\r\nHost: example.test\r\nTransfer-Encoding: #{SECRET}\r\n\r\n",
    content_length: "POST / HTTP/1.1\r\nHost: example.test\r\nContent-Length: #{SECRET}\r\n\r\n"
  }.freeze

  def serve(app = ->(_env) { [ 200, {}, [ "ok" ] ] })
    log = StringIO.new
    server = Puma::Server.new(app, nil, log_writer: Puma::LogWriter.new(StringIO.new, log), min_threads: 1, max_threads: 1)
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    yield port
    log.string
  ensure
    server&.stop(true)
  end

  def send_request(port, request)
    TCPSocket.open("127.0.0.1", port) do |socket|
      socket.write(request)
      socket.read
    end
  end

  should "pin the Puma methods that write or shape an error line" do
    PINNED.each do |key, digest|
      path, name = key.split("#")
      source = nil
      walk = ->(node) { (source = node.slice if node.is_a?(Prism::DefNode) && node.name.to_s == name) || node.compact_child_nodes.each(&walk) }
      walk.(Prism.parse_file(File.join(PUMA_LIB, path)).value)

      assert_equal digest, Digest::SHA256.hexdigest(source.to_s)[0, 16],
                   "puma #{Gem.loaded_specs.fetch('puma').version} changed #{key}. Re-read it, carry the change into " \
                   "ErrorReportLog::PumaLines, keeping its lines free of client text, then pin the new digest"
    end
  end

  should "name a malformed request's fault without quoting the request, with error messages on" do
    with_log_error_messages(true) do
      MALFORMED.each do |place, request|
        log = serve { |port| send_request(port, request) }

        assert_match(/Puma::HttpParserError(501)?/, log, "no line for a bad #{place}")
        assert_not_includes log.downcase, SECRET, "a bad #{place} reached the log"
      end
    end
  end

  should "name the fault Puma's message opens with" do
    with_log_error_messages(true) do
      log = serve { |port| send_request(port, MALFORMED.fetch(:headers)) }

      assert_includes log, "HTTP parse error, malformed request: Puma::HttpParserError: Invalid HTTP format, parsing fails. Bad headers"
    end
  end

  should "name an over-long request URI's fault" do
    log = serve { |port| send_request(port, "GET /#{SECRET * 800} HTTP/1.1\r\nHost: example.test\r\n\r\n") }

    assert_includes log, "Puma::HttpParserError: HTTP element is longer than the allowed length"
    assert_not_includes log, SECRET
  end

  should "leave the request out of an application error's line and cap its message" do
    app = ->(_env) { raise ArgumentError, "x" * 400 }
    request = "GET /#{SECRET}?#{SECRET} HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\nX-Forwarded-For: #{SECRET}\r\n\r\n"

    [ true, false ].each do |on|
      with_log_error_messages(on) do
        log = serve(app) { |port| send_request(port, request) }

        assert_includes log, "Rack app: ArgumentError"
        assert_not_includes log, SECRET
        assert_equal on, log.include?("x" * 250), "message with error messages #{on ? 'on' : 'off'}"
        assert_not_includes log, "x" * 300
      end
    end
  end

  should "keep an error's line to one line with no control characters" do
    io = StringIO.new

    with_log_error_messages(true) do
      Puma::ErrorLogger.new(io).info(error: ArgumentError.new("a\nforged line \e[31m\u2028"), text: "Rack\rapp")
    end

    assert_includes io.string, "Rack\\x0Dapp: ArgumentError"
    assert_no_match(/[\p{Cc}\u2028\u2029]/, io.string.chomp)
  end

  should "leave the request's headers and body out of a debug line" do
    io = StringIO.new
    logger = Puma::ErrorLogger.new(io, env: { "PUMA_DEBUG" => "1" })
    request = Struct.new(:env, :body).new({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/#{SECRET}", "HTTP_COOKIE" => SECRET }, SECRET)
    error = begin
      raise KeyError, "boom"
    rescue KeyError => e
      e
    end

    logger.debug(error:, req: request, text: "Rack app")

    assert_includes io.string, "Rack app: KeyError"
    assert_includes io.string, __FILE__
    assert_not_includes io.string, SECRET
  end

  should "leave a peer certificate's subject out of an SSL error's line" do
    io = StringIO.new
    socket = Struct.new(:peeraddr, :peercert).new([ "AF_INET", 1, "192.0.2.1", "192.0.2.1" ], Struct.new(:subject).new("CN=#{SECRET}"))

    Puma::LogWriter.new(StringIO.new, io).ssl_error(StandardError.new("handshake"), socket)

    assert_includes io.string, "SSL error, peer: 192.0.2.1"
    assert_not_includes io.string, SECRET
  end
end
