# frozen_string_literal: true

require "test_helper"

class CableLogLinesTest < ActiveSupport::TestCase
  SECRET = "fixture-person@example.test"
  CABLE_LIB = File.join(Gem.loaded_specs.fetch("actioncable").full_gem_path, "lib")
  HOOKS = {
    "action_cable/connection/subscriptions.rb" => ErrorReportLog::CableLines::Subscriptions,
    "action_cable/connection/base.rb" => ErrorReportLog::CableLines::Connection,
    "action_cable/connection/internal_channel.rb" => ErrorReportLog::CableLines::Connection,
    "action_cable/channel/base.rb" => ErrorReportLog::CableLines::Channel,
    "action_cable/server/worker.rb" => ErrorReportLog::CableLines::Worker
  }.freeze
  # Each override copies the Rails method it replaces, so a change to one must be read before it is re-pinned.
  COPIED = {
    "action_cable/connection/subscriptions.rb#execute_command" => "159485eec5920366",
    "action_cable/connection/subscriptions.rb#add" => "4c456d353d42a67f",
    "action_cable/connection/subscriptions.rb#remove" => "6aa51e202263fca7",
    "action_cable/connection/base.rb#dispatch_websocket_message" => "a145f5296adb1833",
    "action_cable/connection/base.rb#on_error" => "faedc0b85d53af03",
    "action_cable/connection/base.rb#allow_request_origin?" => "39d4f9d303d34b76",
    "action_cable/connection/base.rb#invalid_request_message" => "2160fc77377bdc94",
    "action_cable/connection/base.rb#successful_request_message" => "e991377c7cf58580",
    "action_cable/connection/internal_channel.rb#process_internal_message" => "e1d891e2f9a19fe7",
    "action_cable/channel/base.rb#perform_action" => "48aa2ba1fce65782",
    "action_cable/server/worker.rb#invoke" => "76b0485e8a4ba557"
  }.freeze
  QUOTING = %i[message inspect action_signature []].freeze

  class FixtureConnection < ActionCable::Connection::Base
    identified_by :current_user
    attr_reader :rescued

    rescue_from(StandardError) { |e| (@rescued ||= []) << e.class }
  end

  class FixtureChannel < ActionCable::Channel::Base
    attr_reader :rescued

    rescue_from(KeyError) { |e| (@rescued ||= []) << e.class }

    def speak = raise(KeyError, SECRET)
    def listen = (@heard = true)
    def heard? = @heard
  end

  class FixtureReceiver
    attr_reader :handled

    def fail_now = raise(KeyError, SECRET * 100)
    def handle_exception = (@handled = true)
  end

  setup do
    @log = StringIO.new
    @logger = ActionCable.server.config.logger
    ActionCable.server.config.logger = ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(@log))
    @user = create(:user)
  end

  teardown { ActionCable.server.config.logger = @logger }

  def connection(origin: "https://#{SECRET}")
    env = Rack::MockRequest.env_for("/cable", "HTTP_ORIGIN" => origin, "HTTP_HOST" => "example.test")
    FixtureConnection.new(ActionCable.server, env).tap { it.current_user = @user }
  end

  def identifier(channel = FixtureChannel.name) = { channel: }.to_json

  def subscribed(conn)
    conn.subscriptions.execute_command("command" => "subscribe", "identifier" => identifier)
    conn.subscriptions.send(:subscriptions).fetch(identifier)
  end

  def bad_commands(conn)
    subscribed(conn)
    commands = conn.subscriptions
    commands.execute_command("command" => "bogus", "identifier" => SECRET)
    commands.execute_command("command" => "subscribe", "identifier" => identifier(SECRET))
    commands.execute_command("command" => "message", "identifier" => SECRET, "data" => "{}")
    commands.execute_command("command" => "message", "identifier" => identifier, "data" => { action: "nope_#{SECRET}" }.to_json)
    commands.execute_command("command" => "message", "identifier" => identifier, "data" => { action: "speak", note: SECRET }.to_json)
    commands.execute_command("command" => "unsubscribe", "identifier" => SECRET)
    commands.execute_command("command" => "unsubscribe", "identifier" => identifier)
  end

  should "copy only Rails methods whose source is unchanged since the copy was read" do
    COPIED.each do |key, digest|
      path, name = key.split("#")
      source = nil
      walk = ->(node) { (source = node.slice if node.is_a?(Prism::DefNode) && node.name.to_s == name) || node.compact_child_nodes.each(&walk) }
      walk.(Prism.parse_file(File.join(CABLE_LIB, path)).value)

      assert_equal digest, Digest::SHA256.hexdigest(source.to_s)[0, 16],
                   "actioncable #{Gem.loaded_specs.fetch('actioncable').version} changed #{key}. Re-read it, carry the change " \
                   "into #{HOOKS.fetch(path)}, keeping its log lines free of client text, then pin the new digest"
    end
  end

  should "override every Action Cable method that writes a message, inspect output or a client value to the log" do
    HOOKS.each do |path, hook|
      tree = Prism.parse_file(File.join(CABLE_LIB, path)).value
      defs = {}
      collect = ->(node) { (defs[node.name] = node if node.is_a?(Prism::DefNode)) || node.compact_child_nodes.each(&collect) }
      collect.(tree)
      quoting = lambda do |node|
        (node.is_a?(Prism::CallNode) && QUOTING.include?(node.name)) ||
          (node.is_a?(Prism::LocalVariableReadNode) && node.name == :message) ||
          node.compact_child_nodes.any?(&quoting)
      end
      writers = []
      walk = lambda do |node, owner|
        owner = node.name if node.is_a?(Prism::DefNode)
        if node.is_a?(Prism::CallNode) && node.receiver.is_a?(Prism::CallNode) && node.receiver.name == :logger && node.name != :debug
          node.arguments&.arguments&.each do |argument|
            helper = defs[argument.name] if argument.is_a?(Prism::CallNode) && argument.receiver.nil?
            writers << (helper ? helper.name : owner) if quoting.(helper || argument)
          end
        end
        node.compact_child_nodes.each { walk.(it, owner) }
      end
      walk.(tree, nil)
      unhooked = writers.uniq - hook.instance_methods(false) - hook.private_instance_methods(false)

      assert_empty unhooked, "actioncable writes client text to the log in #{unhooked.join(', ')} (#{path}). Override it in #{hook}"
    end
  end

  should "hook the overrides into the running app" do
    assert_equal ErrorReportLog::CableLines::Subscriptions, ActionCable::Connection::Subscriptions.ancestors.first
    assert_equal ErrorReportLog::CableLines::Connection, ActionCable::Connection::Base.ancestors.first
    assert_equal ErrorReportLog::CableLines::Channel, ActionCable::Channel::Base.ancestors.first
    assert_equal ErrorReportLog::CableLines::Worker, ActionCable::Server::Worker.ancestors.first
  end

  should "name failed commands by kind, channel and account, quoting nothing the client sent, while the switch is off" do
    with_log_error_messages(false) { bad_commands(connection) }
    log = @log.string
    from = "from #{@user.to_gid_param}"

    assert_includes log, "Received unrecognized command #{from}\n"
    assert_includes log, "Subscription class not found #{from}\n"
    assert_match(/^Could not execute message command #{from} \[RuntimeError\]: \S+:\d+:in /, log)
    assert_match(/^Could not execute unsubscribe command #{from} \[RuntimeError\]: /, log)
    assert_includes log, "Unable to process #{FixtureChannel.name} action #{from}\n"
    assert_includes log, "Unsubscribing from channel #{from}\n"
    assert_includes log, "Unsubscribing from channel: #{FixtureChannel.name} #{from}\n"
    assert_not_includes log, SECRET
  end

  should "name a failed command's channel once the server has found it" do
    conn = connection
    subscribed(conn)
    with_log_error_messages(false) { conn.subscriptions.execute_command("command" => "message", "identifier" => identifier, "data" => "{") }

    assert_match(/^Could not execute message command on #{FixtureChannel.name} from \S+ \[JSON::ParserError\]: /, @log.string)
  end

  should "add the error's message to a failed command's line while the switch is on" do
    with_log_error_messages(true) { connection.subscriptions.execute_command("command" => "message", "identifier" => "fixture", "data" => "{}") }

    assert_includes @log.string, "[RuntimeError: Unable to find subscription with identifier: fixture]: "
  end

  should "name an action only when the channel defines it" do
    conn = connection
    subscribed(conn).perform_action("action" => "subscribed")

    assert_includes @log.string, "Unable to process #{FixtureChannel.name}#subscribed "
  end

  should "keep a failed command from closing the connection, so later commands still run" do
    conn = connection
    channel = subscribed(conn)
    bad_commands(conn)
    conn.subscriptions.execute_command("command" => "subscribe", "identifier" => identifier)
    channel = conn.subscriptions.send(:subscriptions).fetch(identifier)
    conn.subscriptions.execute_command("command" => "message", "identifier" => identifier, "data" => { action: "listen" }.to_json)

    assert channel.heard?
    assert_includes conn.rescued, RuntimeError
  end

  should "hand a failing channel action to the channel's rescue_from" do
    channel = subscribed(connection)
    channel.perform_action("action" => "speak")

    assert_equal [ KeyError ], channel.rescued
  end

  should "write a refused Origin without its value, and still refuse it" do
    assert_not connection.send(:allow_request_origin?)
    assert_equal "Request origin not allowed\n", @log.string
  end

  should "write a socket error's message only while the switch is on, cut at 300 characters" do
    message = "Invalid Sec-WebSocket-Extensions header: #{SECRET * 200}"
    with_log_error_messages(false) { connection.on_error(message) }

    assert_equal "WebSocket error occurred\n", @log.string

    with_log_error_messages(true) { connection.on_error(message) }
    line = @log.string.lines.last.chomp

    assert_equal "WebSocket error occurred: #{message.truncate(300)}", line
  end

  should "write a websocket upgrade, failed or made, without the client's headers" do
    conn = connection
    conn.env.merge!("HTTP_CONNECTION" => SECRET, "HTTP_UPGRADE" => SECRET)
    conn.send(:respond_to_invalid_request)

    assert_match(/\AFailed to upgrade to WebSocket\nFinished "\/cable"/, @log.string)
    assert_equal "Successfully upgraded to WebSocket", conn.send(:successful_request_message)
    assert_not_includes @log.string, SECRET
  end

  should "still hand an error of an anonymous class to the receiver" do
    receiver = FixtureReceiver.new
    receiver.define_singleton_method(:fail_now) { raise Class.new(StandardError) }
    with_log_error_messages(false) { ActionCable.server.worker_pool.invoke(receiver, :fail_now, connection: connection) }

    assert receiver.handled
  end

  should "cap a failed command's error message while the switch is on" do
    with_log_error_messages(true) { connection.subscriptions.execute_command("command" => "message", "identifier" => SECRET * 100, "data" => "{}") }
    described = "RuntimeError: Unable to find subscription with identifier: #{SECRET * 100}".truncate(300)

    assert_includes @log.string, "[#{described}]: "
  end

  should "still write a socket error's line when its message is not valid UTF-8" do
    with_log_error_messages(true) { connection.on_error("Invalid Sec-WebSocket-Extensions header: \xFF") }

    assert_equal "WebSocket error occurred\n", @log.string
  end

  should "ignore a message after the socket closes without quoting it" do
    connection.dispatch_websocket_message(SECRET)

    assert_equal "Ignoring message processed after the WebSocket was closed\n", @log.string
  end

  should "close the connection after an internal message fails, naming the error by class" do
    conn = connection
    closed = false
    failing = Object.new.tap { it.define_singleton_method(:[]) { |_| raise KeyError, SECRET } }
    with_log_error_messages(false) { conn.stub(:close, -> { closed = true }) { conn.send(:process_internal_message, failing) } }

    assert closed
    assert_match(/\AThere was an exception - KeyError\n\S+:\d+:in /, @log.string)
    assert_not_includes @log.string, SECRET
  end

  should "hand a worker's error to its receiver, naming it by class, and cap the message while the switch is on" do
    receiver = FixtureReceiver.new
    with_log_error_messages(false) { ActionCable.server.worker_pool.invoke(receiver, :fail_now, connection: connection) }

    assert receiver.handled
    assert_match(/\AThere was an exception - KeyError\n\S+:\d+:in /, @log.string)
    assert_not_includes @log.string, SECRET

    with_log_error_messages(true) { ActionCable.server.worker_pool.invoke(receiver, :fail_now, connection: connection) }

    assert_includes @log.string, "There was an exception - #{"KeyError: #{SECRET * 100}".truncate(300)}\n"
  end
end
