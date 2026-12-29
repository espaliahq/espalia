# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/system/signal_timeline")
require Rails.root.join("test/support/system/request_trace")

class RequestTraceTest < ActiveSupport::TestCase
  KEY = Rails.application.config.session_options[:key]

  setup { RequestTrace.arm! }

  should "record whether each cookie held a flash, whether the request read it, and what its response wrote" do
    with_flash = session_cookie("flash" => { "discard" => [], "flashes" => { "notice" => "Saved." } })
    without_flash = session_cookie("user_id" => 1)
    post = app_reading_flash({ "set-cookie" => "#{with_flash}; path=/; httponly" }, action: "things#create", status: 303)
    get = app_reading_flash({ "set-cookie" => "#{without_flash}; path=/; httponly" }, action: "things#show")

    post.call(rack_env("POST", "/things", cookie: without_flash))
    get.call(rack_env("GET", "/things/1", cookie: with_flash))

    lines = RequestTrace.marks.map(&:last)
    assert_equal "request 1 started: POST things#create", lines[0]
    assert_equal "request 1 finished 303: POST things#create, id req-POST; flash in its cookie: no; loaded it: no; " \
                 "wrote the session: yes, with a flash", lines[1]
    assert_equal "request 2 finished 200: GET things#show, id req-GET; flash in its cookie: yes; loaded it: yes; " \
                 "wrote the session: yes, without a flash", lines[3]
    assert_no_match(/Saved/, lines.join)
  end

  should "name the session write a later write overtook, by whether each wrote, not by verb" do
    entries = [
      entry(seq: 1, verb: "GET", started_at: 0, finished_at: 50, wrote: :without_flash),
      entry(seq: 2, verb: "POST", started_at: 10, finished_at: 20, wrote: :with_flash),
      entry(seq: 3, verb: "GET", started_at: 12, finished_at: 40, wrote: :without_flash),
      entry(seq: 4, verb: "GET", started_at: 5, finished_at: 45),
      entry(seq: 5, verb: "POST", started_at: 25, finished_at: 30)
    ]

    finished = RequestTrace.describe(entries).map(&:last).grep(/finished/)
    assert_match(/\Arequest 1 finished.*\(began before request 2, 3 wrote the session, and wrote it again after\)\z/, finished[0])
    assert_match(/\Arequest 3 finished.*\(began before request 2 wrote the session, and wrote it again after\)\z/, finished[2])
    assert_no_match(/began before/, finished[3], "a request that wrote no session cannot overwrite one")
    assert_no_match(/request 5/, finished[0], "a POST that wrote no session is no write")
  end

  should "report nothing until armed, and skip assets and cable" do
    RequestTrace.instance_variable_set(:@armed, false)
    app_writing(action: "things#index").call(rack_env("GET", "/things"))
    assert_empty RequestTrace.marks

    RequestTrace.arm!
    app_writing(action: "x#y").call(rack_env("GET", "/assets/app.css"))
    app_writing(action: "x#y").call(rack_env("GET", "/cable"))
    assert_empty RequestTrace.marks
  end

  should "keep a request that was in flight when it armed, and number it first" do
    early = RequestTrace.start(rack_env("GET", "/frames/1"))
    RequestTrace.finish(RequestTrace.start(rack_env("GET", "/done")), status: 200)
    RequestTrace.arm!
    app_writing(action: "things#create").call(rack_env("POST", "/things"))
    RequestTrace.finish(early, status: 200, action: "frames#show")

    lines = RequestTrace.marks.map(&:last)
    assert_equal [ "request 1 started: GET frames#show", "request 2 started: POST things#create" ], lines.grep(/started/)
    assert_no_match(%r{/done}, lines.join)
  end

  should "finish a request whose app raised, so it is not carried into the next click" do
    raising = RequestTrace.new(->(_env) { raise NoMethodError, "boom" })
    assert_raises(NoMethodError) { raising.call(rack_env("GET", "/broken")) }
    RequestTrace.arm!

    assert_empty RequestTrace.marks
  end

  should "keep what a raising request had already done: its action, its id and its flash load" do
    with_flash = session_cookie("flash" => { "discard" => [], "flashes" => { "notice" => "Saved." } })
    raising = lambda do |env|
      env["action_dispatch.request.path_parameters"] = { controller: "things", action: "show" }
      env["action_dispatch.request_id"] = "req-boom"
      env["action_dispatch.request.flash_hash"] = :read
      raise NoMethodError, "boom"
    end
    assert_raises(NoMethodError) { RequestTrace.new(raising).call(rack_env("GET", "/things/1", cookie: with_flash)) }

    assert_equal "request 1 finished (raised): GET things#show, id req-boom; flash in its cookie: yes; loaded it: yes; " \
                 "wrote the session: no", RequestTrace.marks.map(&:last).last
  end

  should "show a request that has not finished as started only" do
    marks = RequestTrace.describe([ entry(seq: 1, verb: "GET", started_at: 5) ])
    assert_equal [ [ 5, "request 1 started: GET (not routed)" ] ], marks
  end

  private

  def entry(**attrs)
    RequestTrace::Entry.new(action: "(not routed)", status: 200, **attrs)
  end

  def rack_env(verb, path, cookie: nil)
    Rack::MockRequest.env_for(path, method: verb).tap { |env| env["HTTP_COOKIE"] = cookie if cookie }
  end

  def app_writing(headers = {}, action:, status: 200, read_flash: false)
    controller, act = action.split("#")
    inner = lambda do |env|
      env["action_dispatch.request.path_parameters"] = { controller:, action: act }
      env["action_dispatch.request_id"] = "req-#{env['REQUEST_METHOD']}"
      env["action_dispatch.request.flash_hash"] = :read if read_flash
      [ status, headers, [] ]
    end
    RequestTrace.new(inner)
  end

  def app_reading_flash(headers = {}, action:, status: 200)
    app_writing(headers, action:, status:, read_flash: true)
  end

  def session_cookie(session)
    jar = ActionDispatch::Request.new(Rails.application.env_config.dup).cookie_jar
    jar.signed_or_encrypted[KEY] = { value: session }
    "#{KEY}=#{Rack::Utils.escape(jar[KEY])}"
  end
end
