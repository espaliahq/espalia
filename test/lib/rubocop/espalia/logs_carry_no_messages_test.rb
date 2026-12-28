# frozen_string_literal: true

require "test_helper"
require "rubocop"
require Rails.root.join("lib/rubocop/cop/espalia/logs_carry_no_messages")

class RuboCop::Cop::Espalia::LogsCarryNoMessagesTest < ActiveSupport::TestCase
  # @param source [String] Ruby source to inspect
  # @return [Array<String>] offense messages, in source order
  def offenses_for(source)
    cop = RuboCop::Cop::Espalia::LogsCarryNoMessages.new
    processed = RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f)
    commissioner = RuboCop::Cop::Commissioner.new([ cop ])
    report = commissioner.investigate(processed)
    assert_empty report.errors
    report.offenses.reject(&:disabled?).sort_by(&:line).map(&:message)
  end

  context "log lines that write what a value says" do
    should "flag an exception message in Rails.logger" do
      messages = offenses_for(%(Rails.logger.warn("[slack] failed: \#{e.class}: \#{e.message}")\n))
      assert_equal 1, messages.size
      assert_match(/ErrorReportLog\.describe\(e\)/, messages.first)
      assert_match(/Rails\.error\.report/, messages.first)
    end

    should "flag every level and a bare logger" do
      %w[debug info warn error fatal unknown].each do |level|
        assert_equal 1, offenses_for(%(logger.#{level}("x \#{error.message}")\n)).size, level
      end
    end

    should "flag full_message, detailed_message, backtrace and inspect" do
      %w[full_message detailed_message backtrace inspect].each do |method|
        assert_equal 1, offenses_for(%(Rails.logger.error("x \#{value.#{method}}")\n)).size, method
      end
    end

    should "flag a message built outside the interpolation" do
      assert_equal 1, offenses_for(%(Rails.logger.warn("x " + e.message.to_s[0, 300])\n)).size
    end

    should "flag the block form" do
      assert_equal 1, offenses_for(%(Rails.logger.info { "x \#{e.message}" }\n)).size
    end

    should "flag a logger reached through another object" do
      assert_equal 1, offenses_for(%(job.logger.warn("x \#{e.message}")\n)).size
    end

    should "flag an exception passed bare" do
      %w[e ex err error exception].each do |name|
        assert_equal 1, offenses_for(%(#{name} = nil\nRails.logger.warn(#{name})\n)).size, name
      end
    end

    should "flag an exception interpolated whole" do
      %w[e ex err error exception].each do |name|
        assert_equal 1, offenses_for(%(#{name} = nil\nRails.logger.warn("x \#{#{name}}")\n)).size, name
      end
    end

    should "flag to_s on an exception" do
      assert_equal 1, offenses_for(%(e = nil\nRails.logger.warn("x " + e.to_s)\n)).size
    end

    should "flag safe navigation" do
      [ %(Rails.logger.warn("x \#{e&.message}")\n),
        %(Rails.logger&.warn("x \#{e.message}")\n),
        %(e = nil\nRails.logger.warn("x " + e&.to_s)\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag Logger#log" do
      assert_equal 1, offenses_for(%(Rails.logger.log(Logger::WARN, "x \#{e.message}")\n)).size
    end

    should "flag an exception written through format, sprintf or String#%" do
      [ %(e = nil\nRails.logger.warn("failed: %s" % e)\n),
        %(e = nil\nRails.logger.warn("failed: %s %s" % [e, id])\n),
        %(e = nil\nRails.logger.warn("failed: %<m>s" % { m: e })\n),
        %(e = nil\nRails.logger.warn(format("failed: %s", e))\n),
        %(e = nil\nRails.logger.warn(sprintf("failed: %s", e))\n),
        %(e = nil\nRails.logger.warn(Kernel.format("failed: %<m>s", m: e))\n),
        %(e = nil\nwarn format("failed: %s", e)\n),
        %(def run(e)\n  line = "failed: %s" % e\n  Rails.logger.warn(line)\nend\n),
        %(def run(e)\n  last_error = e\n  Rails.logger.warn(format("failed: %s", last_error))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept ErrorReportLog.describe and classes inside a format string" do
      [ %(e = nil\nRails.logger.warn("failed: %s" % ErrorReportLog.describe(e))\n),
        %(e = nil\nRails.logger.warn(format("failed: %s tenant=%s", ErrorReportLog.describe(e), tenant.id))\n),
        %(e = nil\nRails.logger.warn("failed: %s" % [e.class])\n),
        %(e = nil\nRails.logger.warn(format("failed: %s", e.class.name))\n),
        %(e = nil\nRails.logger.warn("x %d" % (e ? 1 : 0))\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a message written beside ErrorReportLog.describe" do
      source = %(e = nil\nRails.logger.warn("x \#{ErrorReportLog.describe(e)} \#{e.message}")\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message handed to ErrorReportLog.describe" do
      assert_equal 1, offenses_for(%(Rails.logger.warn("x \#{ErrorReportLog.describe(e.message)}")\n)).size
    end

    should "flag an exception interpolated in the block form" do
      assert_equal 1, offenses_for(%(e = nil\nRails.logger.info { "x \#{e}" }\n)).size
    end
  end

  context "console lines that write what a value says" do
    should "flag abort, puts, print and warn, bare or on Kernel" do
      %w[abort puts print warn Kernel.abort Kernel.puts Kernel.warn].each do |call|
        assert_equal 1, offenses_for(%(#{call} e.message\n)).size, call
      end
    end

    should "flag puts, print and write on the standard streams" do
      %w[$stdout $stderr STDOUT STDERR ::STDERR].each do |stream|
        %w[puts print write].each do |method|
          assert_equal 1, offenses_for(%(#{stream}.#{method}("x \#{e.message}")\n)).size, "#{stream}.#{method}"
        end
      end
    end

    should "flag puts on an IO held in a variable" do
      [ %(io = $stdout\nio.puts(e.message)\n), %(@out.puts(e.backtrace)\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag an exception written whole to the console" do
      [ %(e = nil\nabort "failed: \#{e}"\n), %(e = nil\nputs e\n), %(e = nil\nwarn e.to_s\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end
  end

  context "values carried to a later line in the same method" do
    should "flag a local assigned a message and logged later" do
      [ %(def run\n  msg = e.message\n  Rails.logger.error(msg)\nend\n),
        %(def run\n  line = "x \#{e.full_message}"\n  Rails.logger.warn("failed: \#{line}")\nend\n),
        %(def run\n  first = e.message\n  second = first\n  warn second\nend\n),
        %(def run\n  msg = nil\n  msg ||= e.backtrace\n  $stderr.puts msg\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a collection a message was appended to, printed later" do
      [ %(def run(io)\n  errors = []\n  errors << "x: \#{e.message}"\n  errors.each { |line| io.puts line }\nend\n),
        %(def run\n  errors = []\n  errors.push(e.message)\n  errors.first(5).each { |line| @io.puts "    \#{line}" }\nend\n),
        %(def run\n  @errors << e.message\n  @errors.each { Rails.logger.warn(it) }\nend\n),
        %(def run\n  errors = []\n  errors << e.inspect\n  puts errors\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept a carried value's class or size" do
      [ %(def run\n  msg = e.message\n  Rails.logger.error(msg.class)\nend\n),
        %(def run\n  errors = []\n  errors << e.message\n  puts "\#{errors.size} skipped"\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept a local logged before it carries a message, or in another method" do
      [ %(def run\n  msg = "starting"\n  Rails.logger.info(msg)\n  msg = e.message\nend\n),
        %(def one\n  msg = e.message\nend\n\ndef two\n  Rails.logger.info(msg)\nend\n),
        %(def run\n  copy = first\n  Rails.logger.info(copy)\n  first = e.message\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept a local or collection built from classes and ids" do
      [ %(def run\n  msg = "\#{e.class} tenant=\#{tenant.id}"\n  Rails.logger.warn(msg)\nend\n),
        %(def run\n  errors = []\n  errors << ErrorReportLog.describe(e)\n  errors.each { |line| @io.puts line }\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag an exception held in a local or collection and written whole" do
      [ %(def run(e)\n  last_error = e\n  Rails.logger.warn("failed: \#{last_error}")\nend\n),
        %(def run(e)\n  failures = []\n  failures << e\n  failures.each { |f| $stderr.puts f.message }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept an exception held in a local or collection and named through ErrorReportLog.describe" do
      [ %(def run(e)\n  last_error = e\n  Rails.logger.warn(ErrorReportLog.describe(last_error))\nend\n),
        %(def run(e)\n  failures = []\n  failures << e\n  failures.each { |f| Rails.logger.warn(ErrorReportLog.describe(f)) }\nend\n),
        %(def run(e)\n  failures = []\n  failures << e\n  Rails.logger.warn("\#{failures.size} failed")\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept a local reassigned to something safe before the line" do
      [ %(def run\n  msg = e.message\n  msg = e.class.name\n  Rails.logger.warn(msg)\nend\n),
        %(def run\n  errors = [e.message]\n  errors << e.message\n  errors = []\n  errors.each { |line| puts line }\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept a block parameter name reused in a later, unrelated block" do
      source = %(def run\n  errors = []\n  errors << e.message\n  errors.each { |line| store(line) }\n  rows.each { |line| puts line }\nend\n)
      assert_empty offenses_for(source)
    end

    should "accept a block over a carried collection that gets no element" do
      [ %(def run\n  errors = []\n  errors << e.message\n  errors.size.times { |i| puts i }\nend\n),
        %(def run\n  errors = []\n  errors << e.message\n  errors.each_with_index { |_line, i| puts i }\nend\n),
        %(def run(e)\n  errors = []\n  errors << e\n  errors.group_by(&:class).each { |klass, _| puts klass }\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a collection declared outside a block, appended inside it and printed after it" do
      source = %(def run\n  errors = []\n  rows.each do |row|\n    work(row)\n  rescue RuntimeError => e\n    errors << "row=\#{row.id}: \#{e.message}"\n  end\n  errors.first(5).each { |line| @io.puts "  \#{line}" }\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message a safe write in a branch may leave in place, or a loop may carry round" do
      [ %(def run\n  msg = e.message\n  msg = "x" unless verbose\n  Rails.logger.warn(msg)\nend\n),
        %(def run\n  last = nil\n  items.each do |i|\n    Rails.logger.warn("retry after \#{last}") if last\n    work(i)\n  rescue RuntimeError => e\n    last = e.message\n  end\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a collection of exceptions joined, or mapped through their messages" do
      [ %(def run(e)\n  failures = []\n  failures << e\n  $stderr.puts failures.join("; ")\nend\n),
        %(def run(e)\n  failures = []\n  failures << e\n  Rails.logger.warn(failures.map(&:message).join(", "))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message a safe write in another arm of a branch leaves in place" do
      [ %(def run\n  msg = e.message\n  if quiet\n    msg = "x"\n  else\n    warn msg\n  end\nend\n),
        %(def run\n  msg = e.message\n  quiet ? (msg = "x") : warn(msg)\nend\n),
        %(def run\n  msg = e.message\n  if a\n    msg = "x"\n  elsif b\n    msg = "y"\n  else\n    warn msg\n  end\nend\n),
        %(def run\n  msg = e.message\n  begin\n    msg = "x"\n    work\n  rescue StandardError\n    warn msg\n  end\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept a safe write in the condition of a branch" do
      assert_empty offenses_for(%(def run\n  msg = e.message\n  if (msg = "x")\n    warn msg\n  end\nend\n))
    end

    should "flag a collection of exceptions built as a literal, or read through first and last" do
      [ %(def run(e)\n  failures = [e]\n  puts failures.join(";")\nend\n),
        %(def run(e)\n  failures = [e]\n  puts "failed: \#{failures.last}"\nend\n),
        %(def run(e)\n  failures = []\n  failures << e\n  puts failures.first\nend\n),
        %(def run(e)\n  failures = [e]\n  last = failures.last\n  Rails.logger.warn("failed: \#{last}")\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag more blocks over a carried collection" do
      [ %(def run\n  errors = []\n  errors << e.message\n  errors.collect { |l| puts l }\nend\n),
        %(def run\n  errors = []\n  errors << e.message\n  errors.reverse_each { |l| puts l }\nend\n),
        %(def run\n  errors = []\n  errors << e.message\n  errors.select { |l| l }.each { |l| puts l }\nend\n),
        %(def run(e)\n  failures = [e]\n  failures.map(&:message).each { |m| puts m }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message assigned through ||= on an instance variable, &&= or a multiple assignment" do
      [ %(def run\n  @msg ||= e.message\n  Rails.logger.warn(@msg)\nend\n),
        %(def run\n  msg = "x"\n  msg &&= e.message\n  warn msg\nend\n),
        %(def run\n  a, b = e.message, 1\n  warn a\nend\n),
        %(def run\n  a, b = e.message.split(":")\n  warn b\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept the safe target of a multiple assignment" do
      assert_empty offenses_for(%(def run\n  a, b = e.message, 1\n  warn b\nend\n))
    end

    should "flag a copy made earlier in a loop than the write it copies" do
      source = %(def run\n  last = nil\n  items.each do |i|\n    copy = last\n    warn copy if copy\n    work(i)\n  rescue RuntimeError => e\n    last = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "accept a block parameter that shadows a local carrying a message" do
      source = %(def run\n  line = e.message\n  store(line)\n  rows.each { |line| puts line }\nend\n)
      assert_empty offenses_for(source)
    end

    should "accept a local named like an exception that holds a safe string, and its copies" do
      [ %(def run(e)\n  error = ErrorReportLog.describe(e)\n  Rails.logger.warn(error)\nend\n),
        %(def run(e)\n  error = ErrorReportLog.describe(e)\n  failures = []\n  failures << error\n  failures.each { |f| Rails.logger.warn(f) }\nend\n),
        %(def run\n  err = "timed out"\n  failures = [err]\n  failures.each { |f| puts f }\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a rescued exception a safe write in a branch may leave in place" do
      source = %(def run\n  work\nrescue StandardError => error\n  error = "x" if quiet\n  Rails.logger.warn(error)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "accept a write later in a block that runs once, or after a reset in the loop" do
      [ %(task :a do\n  msg = "starting"\n  puts msg\n  msg = e.message\nend\n),
        %(def run\n  ActsAsTenant.with_tenant(t) do\n    msg = "starting"\n    puts msg\n    msg = e.message\n  end\nend\n),
        %(def run\n  items.each do |i|\n    status = "pending"\n    puts status\n    work(i)\n  rescue RuntimeError => e\n    status = e.message\n  end\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a write later in a loop that no reset precedes" do
      source = %(def run\n  status = nil\n  items.each do |i|\n    puts status\n    status = "pending"\n    work(i)\n  rescue RuntimeError => e\n    status = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "accept a shape read behind a call that hands elements on" do
      [ %(def run\n  errors = []\n  errors << e.message\n  puts "\#{errors.compact.size} failed"\nend\n),
        %(def run\n  errors = []\n  errors << e.message\n  puts errors.select { |l| l }.size\nend\n),
        %(def run(e)\n  failures = [e]\n  puts failures.uniq.count\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a carried value passed into a call and logged from its result" do
      source = %(def run\n  errors = []\n  errors << e.message\n  n = tally(errors)\n  puts n\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "accept a safe field read off a hash built with a message" do
      [ %(def run\n  ctx = { tenant: t.id, error: e.message }\n  Rails.logger.info("tenant=\#{ctx[:tenant]}")\nend\n),
        %(def run\n  ctx = { "tenant" => t.id, "error" => e.message }\n  Rails.logger.info(ctx.fetch("tenant"))\nend\n),
        %(def run(e)\n  ctx = { tenant: t.id, error: e }\n  Rails.logger.info(ctx.dig(:tenant))\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a field that carries the message, or the hash written whole" do
      [ %(def run\n  ctx = { tenant: t.id, error: e.message }\n  Rails.logger.info(ctx[:error])\nend\n),
        %(def run\n  ctx = { tenant: t.id, error: e.message }\n  Rails.logger.info(ctx)\nend\n),
        %(def run(e)\n  ctx = { error: e }\n  Rails.logger.info("failed: \#{ctx[:error]}")\nend\n),
        %(def run(e)\n  ctx = { error: e }\n  puts ctx\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx[:tenant] = e.message\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx.merge!(tenant: e.message)\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx = { tenant: e.message } if verbose\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { **base, error: e.message }\n  Rails.logger.info(ctx[:tenant])\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a block parameter that shadows a local when its collection carries messages" do
      [ %(def run\n  line = "x"\n  errors = []\n  errors << e.message\n  errors.each { |line| puts line }\nend\n),
        %(def run(e)\n  e = "x"\n  failures = [StandardError.new]\n  failures << e\n  failures.each { |e| puts e }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a local named like an exception assigned a string with a carried part, or a string on some branches" do
      [ %(def run(e)\n  msg = e.message\n  error = "failed: \#{msg}"\n  Rails.logger.warn(error)\nend\n),
        %(def run(e)\n  msg = e.message\n  error = "failed: " + msg\n  Rails.logger.warn(error)\nend\n),
        %(def run(e)\n  error = "timed out" if quiet\n  Rails.logger.warn(error)\nend\n),
        %(def run\n  e = "none"\n  e = last_error if failed\n  Rails.logger.warn(e)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag an exception rescued into a name that held a string" do
      [ %(def run\n  e = "pending"\n  begin\n    work\n  rescue StandardError => e\n    Rails.logger.warn(e)\n  end\nend\n),
        %(def run\n  error = ErrorReportLog.describe(x)\n  work\nrescue StandardError => error\n  puts "failed: \#{error}"\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a collection of exceptions walked by a for loop" do
      source = %(def run(e)\n  failures = [e]\n  for f in failures\n    puts f\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a carried field read back, through a nested literal or dig" do
      [ %(def run\n  msg = e.message\n  ctx = { tenant: t.id, error: msg }\n  Rails.logger.info(ctx[:error])\nend\n),
        %(def run\n  ctx = { meta: { error: e.message } }\n  Rails.logger.info(ctx[:meta][:error])\nend\n),
        %(def run\n  ctx = { meta: { error: e.message } }\n  Rails.logger.info(ctx.fetch(:meta).fetch(:error))\nend\n),
        %(def run\n  ctx = { meta: { error: e.message } }\n  Rails.logger.info(ctx.dig(:meta, :error))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept a field or element read off a local named like an exception that holds no exception" do
      [ %(def run\n  error = JSON.parse(body)["error"]\n  Rails.logger.warn("code=\#{error['code']}")\nend\n),
        %(def run\n  error = response.fetch(:error)\n  error.each { |k, _| Rails.logger.info(k) }\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept an id logged off a record a message was written to" do
      [ %(def run\n  run.update(last_error: e.message)\n  Rails.logger.warn("sync failed run=\#{run.id}")\nend\n),
        %(def run\n  run.update!(last_error: e.message)\n  Rails.logger.warn("sync failed run=\#{run.id}")\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "read a value mapped through a block" do
      assert_empty offenses_for(%(def run\n  names = items.map { |i| i.name }\n  puts names.size\nend\n))
      assert_equal 1, offenses_for(%(def run(failures)\n  lines = failures.map { |f| f.message }\n  puts lines\nend\n)).size
    end

    should "flag a name like an exception read off a collection or field the cop cannot clear" do
      [ %(def run\n  failures = []\n  items.each { |i| failures << i.error }\n  failures.each { |e| Rails.logger.warn(e) }\nend\n),
        %(def run\n  ctx = { error: result.error }\n  error = ctx[:error]\n  Rails.logger.warn(error)\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  error = ctx[:missing]\n  Rails.logger.warn(error)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message written to a literal hash after an earlier write to it" do
      [ %(def run\n  payload = {}\n  payload[:status] = "failed"\n  payload[:error] = e.message\n  Rails.logger.warn(payload[:error])\nend\n),
        %(def run\n  payload = {}\n  payload[:status] = "failed"\n  payload[:error] = e.message\n  Rails.logger.warn(payload.to_json)\nend\n),
        %(def run\n  payload = {}\n  payload.merge!(status: "failed")\n  payload.store(:error, e.message)\n  Rails.logger.warn(payload[:error])\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept a safe field after later writes the cop follows" do
      source = %(def run\n  payload = {}\n  payload[:status] = "failed"\n  payload[:error] = e.message\n  Rails.logger.warn(payload[:status])\nend\n)
      assert_empty offenses_for(source)
    end

    should "flag a field of a literal hash changed where the cop cannot follow" do
      [ %(def run\n  ctx = { tenant: t.id, error: e.message }\n  ctx[:tenant] ||= e.message\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx[:tenant] += e.message\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx.deep_merge!(tenant: e.message)\n  Rails.logger.info(ctx[:tenant])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  other = ctx\n  other[:tenant] = e.message\n  error = ctx[:tenant]\n  Rails.logger.info(error)\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  fill(ctx)\n  error = ctx[:tenant]\n  Rails.logger.info(error)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message a splat takes in a multiple assignment" do
      [ %(def run\n  a, *rest = id, code, e.message\n  warn rest\nend\n),
        %(def run\n  *rest, last = e.message, code, id\n  warn rest\nend\n),
        %(def run\n  a, *rest, b = id, e.message, code, more\n  warn rest\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run\n  a, *rest, b = id, code, e.message\n  warn rest\nend\n))
    end

    should "flag a message stored into a hash the cop cannot see built" do
      [ %(def run\n  ctx = build_context\n  ctx[:error] = e.message\n  Rails.logger.info(ctx)\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  other = ctx\n  other[:error] = e.message\n  Rails.logger.info(other)\nend\n),
        %(def run\n  ctx = build_context\n  ctx.store(:error, e.message)\n  Rails.logger.info(ctx[:error])\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message written through a field or changed into a local the cop follows" do
      [ %(def run\n  error = { notes: [] }\n  error[:notes] << e.message\n  Rails.logger.info(error)\nend\n),
        %(def run\n  ctx = { notes: [] }\n  ctx[:notes] << e.message\n  Rails.logger.info(ctx[:notes])\nend\n),
        %(def run\n  error = []\n  error.insert(0, e.message)\n  Rails.logger.info(error)\nend\n),
        %(def run\n  notes = []\n  notes.replace([e.message])\n  Rails.logger.info(notes)\nend\n),
        %(def run\n  error = "pending"\n  error.replace(result.text)\n  Rails.logger.info(error)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "keep a hash in one method from changing a name in another" do
      source = %(def a\n  error = { code: 1 }\n  error\nend\n\ndef b(e)\n  error = ErrorReportLog.describe(e)\n  notify(error)\n  Rails.logger.warn(error)\nend\n)
      assert_empty offenses_for(source)
    end

    should "count only ErrorReportLog's flag-gated methods as safe" do
      [ %(def run(e)\n  error = ErrorReportLog.capped(e)\n  Rails.logger.warn(error)\nend\n),
        %(def run(e)\n  Rails.logger.warn(ErrorReportLog.capped(e))\nend\n),
        %(def run(e)\n  line = ErrorReportLog.capped(e.message)\n  Rails.logger.warn(line)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      [ %(def run(e)\n  Rails.logger.warn(ErrorReportLog.capped(ErrorReportLog.describe(e)))\nend\n),
        %(def run(e)\n  error = ErrorReportLog.message_of(e)\n  Rails.logger.warn(error)\nend\n),
        %(def run(e)\n  error = ErrorReportLog.location_of(e)\n  Rails.logger.warn(error)\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "keep the name rule to a bare read when a branch or a second use clears nothing" do
      [ %(def run\n  error = response.fetch(:error) if failed\n  Rails.logger.warn("code=\#{error['code']}")\nend\n),
        %(def run\n  error = { code: "x" }\n  notify(error)\n  Rails.logger.warn(error[:code])\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a name like an exception holding a string that interpolates a value the cop cannot read" do
      source = %(def report(failure)\n  error = "Sync failed: \#{failure}"\n  Rails.logger.warn(error)\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(%(def report(failure)\n  error = "Sync failed: \#{failure.class}"\n  Rails.logger.warn(error)\nend\n))
    end

    should "flag a field changed through a second name for it" do
      source = %(def run\n  ctx = { notes: [], error: e.message }\n  notes = ctx[:notes]\n  notes << e.message\n  Rails.logger.info(ctx[:notes])\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "map a splat with too few values as Ruby does" do
      assert_equal 1, offenses_for(%(def run\n  a, *rest, code, msg = id, e.message\n  warn code\nend\n)).size
      assert_empty offenses_for(%(def run\n  a, *rest, code, msg = id, e.message\n  warn msg\nend\n))
    end

    should "accept a write in a for target or an ensure clause that replaces a message" do
      [ %(def run\n  msg = e.message\n  report(msg)\n  for msg in names\n    puts msg\n  end\nend\n),
        %(def run\n  begin\n    msg = e.message\n    work\n  ensure\n    msg = "done"\n  end\n  Rails.logger.info(msg)\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a message held before a for loop that may never set its target" do
      source = %(def run\n  msg = e.message\n  for msg in names\n  end\n  Rails.logger.info(msg)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message written to a field by a multiple assignment or a rescue" do
      [ %(def run\n  ctx = { tenant: t.id }\n  ctx[:error], status = e.message, :failed\n  Rails.logger.info(ctx)\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  ctx[:error], status = e.message, :failed\n  Rails.logger.info(ctx[:error])\nend\n),
        %(def run\n  ctx = { tenant: t.id }\n  begin\n    work\n  rescue StandardError => ctx[:error]\n  end\n  Rails.logger.info(ctx)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run\n  ctx = { tenant: t.id }\n  ctx[:error], status = e.message, :failed\n  Rails.logger.info(status)\nend\n))
    end

    should "flag a message merged into a hash the cop cannot see built" do
      source = %(def run\n  ctx = build_context\n  ctx.merge!(error: e.message)\n  Rails.logger.info(ctx)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag an exception nested in a literal" do
      [ %(def run(e)\n  ctx = { meta: { error: e } }\n  Rails.logger.info(ctx)\nend\n),
        %(def run(e)\n  rows = [[e, id]]\n  puts rows\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a compound assignment of a value the cop cannot read to a local it held safe" do
      source = %(def report(failure)\n  error = "Sync failed: "\n  error += failure.to_s\n  Rails.logger.warn(error)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message taken by a nested target in a multiple assignment" do
      source = %(def run\n  msg = "x"\n  (msg, code), other = [e.message, 1], 2\n  Rails.logger.warn(msg)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag an exception read off a collection by position or by search" do
      [ %(def run(e)\n  failures = [e]\n  Rails.logger.warn("failed: \#{failures[0]}")\nend\n),
        %(def run(e)\n  failures = [e]\n  Rails.logger.warn("failed: \#{failures.fetch(0)}")\nend\n),
        %(def run(e)\n  failures = [e]\n  Rails.logger.warn("failed: \#{failures.at(i)}")\nend\n),
        %(def run(e)\n  failures = [e]\n  last = failures.find { |f| f.fatal? }\n  Rails.logger.warn("x \#{last}")\nend\n),
        %(def run(e)\n  failures = [e]\n  Rails.logger.warn("x \#{failures.detect(&:fatal?)}")\nend\n),
        %(def run(e)\n  failures = [e]\n  Rails.logger.warn("x \#{failures.max_by(&:at)}")\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run(e)\n  failures = [e]\n  Rails.logger.warn("x \#{failures[0].class}")\nend\n))
    end

    should "flag a collection mapped in place to the messages it holds" do
      [ %(def run(e)\n  failures = [e]\n  failures.map!(&:message)\n  Rails.logger.warn(failures.first.truncate(80))\nend\n),
        %(def run(e)\n  failures = [e]\n  failures.collect! { |f| f.message }\n  Rails.logger.warn(failures.first.truncate(80))\nend\n),
        %(def run(e)\n  names = ["a"]\n  names.map! { |n| "\#{n}: \#{e.message}" }\n  Rails.logger.warn(names.join)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run(e)\n  names = ["a"]\n  names.map! { |n| n.upcase }\n  Rails.logger.warn(names.join)\nend\n))
    end

    should "flag a message written through an element of a collection or a field" do
      [ %(def run(e)\n  ctx = { list: [+""] }\n  ctx[:list].first << e.message\n  Rails.logger.info(ctx[:list].join)\nend\n),
        %(def run(e)\n  ctx = { list: [+""] }\n  ctx[:list].each { |l| l << e.message }\n  Rails.logger.info(ctx[:list].join)\nend\n),
        %(def run(e)\n  lines = [+""]\n  lines.each { |l| l << e.message }\n  puts lines.join\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      shared = %(def run(e)\n  s = +""\n  ctx = { list: [s], copy: s }\n  ctx[:list].first << e.message\n  Rails.logger.info(ctx[:copy])\nend\n)
      assert_equal 1, offenses_for(shared).size
    end

    should "accept a local first set inside a loop block, which each pass starts afresh" do
      source = %(def run\n  items.each do |i|\n    msg = "start" if verbose\n    puts msg if msg\n    work(i)\n  rescue => e\n    msg = e.message\n  end\nend\n)
      assert_empty offenses_for(source)
      outside = %(def run\n  msg = nil\n  items.each do |i|\n    puts msg if msg\n    work(i)\n  rescue => e\n    msg = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(outside).size
      loop_while = %(def run\n  msg = nil\n  while more?\n    puts msg if msg\n    msg = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(loop_while).size
    end

    should "accept an ids-only line after saving an error onto each record" do
      source = %(def run(batch)\n  work\nrescue => e\n  batch.each { |row| row.update!(sync_error: e.message) }\n  Rails.logger.info("failed ids=\#{batch.map(&:id).join(',')}")\nend\n)
      assert_empty offenses_for(source)
    end

    should "flag a block local kept across a retry" do
      source = %(def run\n  items.each do |i|\n    msg = "start" if verbose\n    puts msg if msg\n    work(i)\n  rescue => e\n    msg = e.message\n    retry\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag an in-place map to messages on a field or on a collection of unknown kind" do
      [ %(def run(e)\n  ctx = { list: [e] }\n  ctx[:list].map!(&:message)\n  Rails.logger.warn(ctx[:list].first.truncate(80))\nend\n),
        %(def run(failures)\n  failures.map!(&:message)\n  Rails.logger.warn(failures.join)\nend\n),
        %(def run(e)\n  names = fetch_names\n  names.map! { |n| "\#{n}: \#{e.message}" }\n  puts names.join\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag an in-place map whose block writes each exception through to_s" do
      [ %(def run(e)\n  failures = [e]\n  failures.map! { |f| f.to_s }\n  Rails.logger.warn(failures.first.truncate(80))\nend\n),
        %(def run(e)\n  failures = [e]\n  failures.map! { |f| "\#{f.class}: \#{f}" }\n  Rails.logger.warn(failures.first.truncate(80))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message written through an element found by a block" do
      source = %(def run(e)\n  ctx = { list: [+""] }\n  ctx[:list].find { |l| l.empty? } << e.message\n  Rails.logger.info(ctx[:list].join)\nend\n)
      assert_equal 1, offenses_for(source).size
      plain = %(def run(e)\n  lines = [+""]\n  lines.find { |l| l.empty? } << e.message\n  puts lines.join\nend\n)
      assert_equal 1, offenses_for(plain).size
    end

    should "flag a message written through an element of a nested loop" do
      source = %(def run(e)\n  groups = [[+""]]\n  groups.each { |g| g.each { |l| l << e.message } }\n  puts groups.flatten.join\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "finish on a block whose parameter shadows the collection it iterates" do
      [ %(def run(list)\n  list.each { |list| list << list.size }\nend\n),
        %(def run(groups)\n  groups.each { it.each { it << 1 } }\nend\n),
        %(def run(list, e)\n  list.each { |list| list << e.message }\n  puts list.join\nend\n) ].each do |source|
        Timeout.timeout(5) { offenses_for(source) }
      end
    end

    should "flag a message stored or written into each element of a collection it does not follow" do
      [ %(def run(results, e)\n  results.each { |r| r[:error] = e.message }\n  Rails.logger.info("results=\#{results.to_json}")\nend\n),
        %(def run(lines, e)\n  lines.each { |l| l.sub!("ERR", e.message) }\n  puts lines.join\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag an in-place map to messages on an element, and accept ids mapped to strings" do
      source = %(def run(batches)\n  batches.each { |b| b.map!(&:message) }\n  puts batches.flatten.join\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(%(def run(ids)\n  ids.map!(&:to_s)\n  Rails.logger.info("ids=\#{ids.join(',')}")\nend\n))
      assert_equal 1, offenses_for(%(def run(e)\n  failures = [e]\n  failures.map!(&:to_s)\n  Rails.logger.warn(failures.join)\nend\n)).size
    end

    should "accept an ids-only line after any record call on each element" do
      [ %(def run(deliveries)\n  work\nrescue => e\n  deliveries.each { |d| d.update(error: e.message) }\n  Rails.logger.info("failed=\#{deliveries.map(&:id)}")\nend\n),
        %(def run(deliveries)\n  work\nrescue => e\n  attrs = { status: "failed", error: e.message }\n  deliveries.each { |d| d.update!(attrs) }\n  Rails.logger.info("ids=\#{deliveries.map(&:id).join(',')}")\nend\n),
        %(def run(jobs)\n  work\nrescue => e\n  jobs.each { |j| j.fail!(e.message) }\n  Rails.logger.info("ids=\#{jobs.map(&:id).join(',')}")\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "flag a message merged into each hash of a collection it does not follow" do
      [ %(def run(contexts)\n  work\nrescue => e\n  contexts.each { |c| c.merge!(error: e.message) }\n  Rails.logger.info(contexts.to_json)\nend\n),
        %(def run(contexts)\n  work\nrescue => e\n  contexts.each { |c| c.deep_merge!(error: e.message) }\n  Rails.logger.info(contexts.to_json)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "accept a record's id after a compound write to one of its attributes" do
      source = %(def run(e)\n  @run.last_error ||= e.message\n  Rails.logger.warn("sync failed run=\#{@run.id}")\nend\n)
      assert_empty offenses_for(source)
      field = %(def run(e)\n  ctx = {}\n  ctx[:error] ||= e.message\n  Rails.logger.warn(ctx[:error])\nend\n)
      assert_equal 1, offenses_for(field).size
    end

    should "accept a record's id after a message is stored into one of its fields" do
      source = %(def run(id, e)\n  run = Run.find(id)\n  run[:last_error] = e.message\n  Rails.logger.warn("sync failed run=\#{run.id}")\nend\n)
      assert_empty offenses_for(source)
      [ %(def run(id, e)\n  run = Run.find(id)\n  run[:last_error] = e.message\n  Rails.logger.warn("failed \#{run[:last_error]}")\nend\n),
        %(def run(e)\n  ctx = params\n  ctx[:error] = e.message\n  Rails.logger.warn(ctx)\nend\n),
        %(def run(e)\n  ctx = params\n  ctx[:error] = e.message\n  Rails.logger.warn(ctx.to_json)\nend\n) ].each do |flagged|
        assert_equal 1, offenses_for(flagged).size, flagged
      end
    end

    should "accept a record's id after a compound write to one of its fields" do
      source = %(def run(record, e)\n  record[:last_error] ||= e.message\n  Rails.logger.warn("sync failed run=\#{record.id}")\nend\n)
      assert_empty offenses_for(source)
      field = %(def run(record, e)\n  record[:last_error] ||= e.message\n  Rails.logger.warn(record[:last_error])\nend\n)
      assert_equal 1, offenses_for(field).size
    end

    should "accept a record's id after a message is spread or rescued into one of its attributes" do
      [ %(def run(record, e)\n  record.last_error, status = e.message, :failed\n  Rails.logger.warn("sync failed run=\#{record.id} \#{status}")\nend\n),
        %(def run(record)\n  work\nrescue => record.error\n  Rails.logger.warn("sync failed run=\#{record.id}")\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
      hash = %(def run(e)\n  ctx = {}\n  ctx[:error], status = e.message, :failed\n  Rails.logger.warn(ctx[:error])\nend\n)
      assert_equal 1, offenses_for(hash).size
    end

    should "give a hash's messages to the value parameter of a two-parameter block, not the key" do
      build = %(  failures = {}\n  items.each { |i| work(i) rescue (failures[i.id] = $!.message) }\n)
      assert_empty offenses_for(%(def run(items)\n#{build}  failures.each { |id, _msg| Rails.logger.warn("failed id=\#{id}") }\nend\n))
      assert_equal 1, offenses_for(%(def run(items)\n#{build}  failures.each { |id, msg| Rails.logger.warn("failed: \#{msg}") }\nend\n)).size
    end

    should "flag a message written into a block parameter when the block logs it" do
      [ %(def run(rows, e)\n  rows.each { |row| row[:error] = e.message; Rails.logger.info(row) }\nend\n),
        %(def run(lines, e)\n  lines.each { |l| l << e.message; puts l }\nend\n),
        %(def run(path, e)\n  File.readlines(path).each { |l| l << e.message; puts l }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message read back from the attribute it was written to" do
      [ %(def run(run, e)\n  run[:last_error] = e.message\n  Rails.logger.warn("failed \#{run.last_error}")\nend\n),
        %(def run(record, e)\n  record.last_error, status = e.message, :failed\n  Rails.logger.warn(record.last_error)\nend\n),
        %(def run(record, e)\n  record[:last_error] ||= e.message\n  Rails.logger.warn(record.last_error)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run(run, e)\n  run[:last_error] = e.message\n  Rails.logger.warn("run=\#{run.id}")\nend\n))
    end

    should "flag a hash it does not follow written through a call that returns its contents" do
      [ %(def run(e)\n  ctx = params\n  ctx[:error] = e.message\n  Rails.logger.warn(ctx.merge(id: 1))\nend\n),
        %(def run(e)\n  ctx = params\n  ctx[:error] = e.message\n  Rails.logger.warn(ctx.except(:token))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message written into an array by index" do
      source = %(def run(lines, e)\n  lines[0] = e.message\n  puts lines.first\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "accept an ids-only line after a record call on an element picked out of a collection" do
      [ %(def run(records, e)\n  records.first.update!(error: e.message)\n  Rails.logger.info("ids=\#{records.map(&:id)}")\nend\n),
        %(def run(jobs, id, e)\n  jobs.find { |j| j.id == id }.fail!(e.message)\n  Rails.logger.info("ids=\#{jobs.map(&:id)}")\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "give a hash's messages to the pair, not the index, in each_with_index" do
      build = %(  failures = {}\n  items.each { |i| work(i) rescue (failures[i.id] = $!.message) }\n)
      assert_equal 1, offenses_for(%(def run(items)\n#{build}  failures.each_with_index { |pair, i| Rails.logger.warn("\#{pair}") }\nend\n)).size
      assert_empty offenses_for(%(def run(items)\n#{build}  failures.each_with_index { |pair, i| Rails.logger.warn("n=\#{i}") }\nend\n))
    end

    should "accept a local assigned afresh after a message was stored into its old value" do
      source = %(def run(tenant, e)\n  run = Run.find(1)\n  run[:last_error] = e.message\n  run = Run.new(tenant:)\n  Rails.logger.info(run.to_json)\nend\n)
      assert_empty offenses_for(source)
    end

    should "accept a write into a new array built from a collection" do
      [ %(def run(lines, e)\n  lines.each_slice(10) { |batch| batch << e.message; send_batch(batch) }\n  puts lines.join\nend\n),
        %(def run(lines, e)\n  lines.first(2) << e.message\n  puts lines.join\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "accept an in-place map whose block mentions a message but returns something else" do
      source = %(def run(e)\n  names = fetch_names\n  names.map! { |n| ErrorReport.note(e.message); n.upcase }\n  Rails.logger.info(names.join)\nend\n)
      assert_empty offenses_for(source)
    end

    should "flag a message stored with store and read back by its name" do
      source = %(def run(opts, e)\n  opts.store(:last_error, e.message)\n  Rails.logger.warn(opts.last_error)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a stored message read back through anything but an id, another field or a shape" do
      [ %(def run(params, e)\n  params[:error] = e.message\n  params.each { |k, v| Rails.logger.info("\#{k}=\#{v}") }\nend\n),
        %(def run(e)\n  ctx = params\n  ctx[:error] = e.message\n  Rails.logger.warn(ctx.compact)\nend\n),
        %(def run(e, keys)\n  ctx = params\n  ctx[:error] = e.message\n  keys.each { |k| Rails.logger.info("\#{k}=\#{ctx[k]}") }\nend\n),
        %(def run(record, e)\n  record[:last_error] = e.message\n  Rails.logger.warn(record.attributes)\nend\n),
        %(def run(e)\n  ctx = params\n  ctx[:error] = { msg: e.message }\n  Rails.logger.warn(ctx.dig(:error, :msg))\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      [ "run.id", "run.tenant_id", "run[:status]", "run.size" ].each do |read|
        assert_empty offenses_for(%(def run(run, e)\n  run[:last_error] = e.message\n  Rails.logger.warn("x=\#{#{read}}")\nend\n)), read
      end
    end

    should "accept the ids of a collection after a message is stored into a field of each element" do
      source = %(def run(rows)\n  work\nrescue => e\n  rows.each { |row| row[:last_error] = e.message }\n  Rails.logger.info("failed ids=\#{rows.map(&:id).join(',')}")\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("rows.map(&:id).join(',')", "rows")).size
    end

    should "keep a literal hash's fields known after one element is read out of a field" do
      source = %(def run(job, ids, e)\n  result = { id: job.id, error: e.message, ids: ids }\n  first_id = result[:ids].first\n  Rails.logger.info("job \#{result[:id]} first=\#{first_id}")\nend\n)
      assert_empty offenses_for(source)
    end

    should "accept a collection after a write into a block parameter rebound to a copy" do
      source = %(def run(lines, e)\n  lines.each { |l| l = l.dup; l << e.message; send_alert(l) }\n  puts lines.join\nend\n)
      assert_empty offenses_for(source)
    end

    should "flag a message appended to a memo and logged on a later pass" do
      source = %(def run(items, e)\n  items.each_with_object([]) do |item, acc|\n    Rails.logger.info(acc.last) if acc.any?\n    acc << e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message written two fields deep when the outer field is read" do
      [ %(def run(ctx, e)\n  ctx[:a][:b] = e.message\n  Rails.logger.info(ctx[:a])\nend\n),
        %(def run(ctx, e)\n  ctx[:a][:b] = e.message\n  Rails.logger.info(ctx[:a][:b])\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run(ctx, e)\n  ctx[:a][:b] = e.message\n  Rails.logger.info(ctx[:tenant_id])\nend\n))
    end

    should "flag a message a hash holds as a key when a block over the hash logs the key" do
      source = %(def run(e)\n  seen = {}\n  seen.merge!(e.message => 1)\n  seen.each { |msg, n| Rails.logger.warn(msg) }\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message written into a block parameter through a field or a bang call" do
      [ %(def run(jobs, e)\n  jobs.each do |job|\n    job[:meta].update(error: e.message)\n    Rails.logger.info("meta=\#{job[:meta]}")\n  end\nend\n),
        %(def run(e)\n  rows = [{}]\n  rows.each { |row| row.with_defaults!(note: e.message); Rails.logger.info(row) }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "flag a message rescued or spread into a field with a key that is not a literal" do
      [ %(def run(ctx, key)\n  work\nrescue => ctx[key]\n  Rails.logger.warn("failed: \#{ctx[:error]}")\nend\n),
        %(def run(ctx, key, e)\n  ctx[key], ok = e.message, false\n  Rails.logger.warn("failed: \#{ctx[:error]}")\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
    end

    should "keep a message nested in one field when another field is written" do
      source = %(def run(e)\n  ctx = { a: {} }\n  ctx[:a][:b] = e.message\n  ctx[:status] = "done"\n  warn ctx[:a]\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message written into an element found by a block-pass search" do
      source = %(def run(rows, e)\n  rows.find(&:open?)[:error] = e.message\n  Rails.logger.warn(rows)\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(%(def run(rows, e)\n  rows.first(2)[0] = e.message\n  Rails.logger.warn(rows.size)\nend\n))
    end

    should "flag a message key of a hash built outside any method" do
      source = %(e = StandardError.new("private")\nseen = {}\nseen.merge!(e.message => 1)\nseen.each { |key, _| warn key }\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message key stored later in a loop around the read" do
      source = %(def run(e)\n  seen = {}\n  2.times do\n    seen.each { |key, _| warn key }\n    seen.merge!(e.message => 1)\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message key of an instance-variable hash" do
      source = %(def run(e)\n  @seen = {}\n  @seen.merge!(e.message => 1)\n  @seen.each { |key, _| warn key }\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "keep other fields known after a message is merged into each element" do
      source = %(def run(contexts, e)\n  contexts.each { |c| c.merge!(error: e.message) }\n  Rails.logger.info("first=\#{contexts.first[:id]}")\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("first[:id]", "first[:error]")).size
      assert_equal 1, offenses_for(source.sub(/"first=.*"/, "contexts.to_json")).size
      assert_equal 1, offenses_for(source.sub("c.merge!(error: e.message)", "c.merge!(extra.merge(error: e.message))")).size
    end

    should "keep other fields known after a message is merged into a hash handed in" do
      source = %(def run(ctx, e)\n  ctx.merge!(error: e.message)\n  Rails.logger.info("id=\#{ctx[:id]}")\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("ctx[:id]", "ctx[:error]")).size
    end

    should "follow a message through any number of locals in a loop" do
      source = %(def run(items)\n  a = b = c = d = f = nil\n  items.each do |i|\n    warn f if f\n    f = d\n    d = c\n    c = b\n    b = a\n    work(i)\n  rescue RuntimeError => e\n    a = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag an attribute read back after a message was written to it" do
      source = %(def run(record)\n  work\nrescue => record.error\n  Rails.logger.warn("failed: \#{record.error}")\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(source.sub("record.error}", "record.id}"))
      assert_equal 1, offenses_for(%(def run(record, e)\n  record.last_error, status = e.message, :failed\n  Rails.logger.warn(record.last_error)\nend\n)).size
      assert_empty offenses_for(%(def run(record, e)\n  record.last_error, status = e.message, :failed\n  Rails.logger.warn(record.id)\nend\n))
    end

    should "flag the values of a hash whose keys carry a message, as its keys" do
      source = %(def run(e)\n  seen = {}\n  seen.merge!(e.message => 1)\n  seen.each { |key, n| Rails.logger.info("count=\#{n}") }\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_equal 1, offenses_for(source.sub("count=\#{n}", "key=\#{key}")).size
      assert_equal 1, offenses_for(source.sub("seen.merge!(e.message => 1)", "seen.merge!(e.message => e.message)")).size
      assert_equal 1, offenses_for(source.sub("seen.merge!(e.message => 1)", "seen.merge!(e.message => 1)\n  seen.merge!(other)")).size
    end

    should "mark only the field an element was picked from when the element is written, on a hash whose every write the method holds" do
      source = %(def run(e)\n  ctx = { list: [ {} ], tenant_id: 1 }\n  ctx[:list].first[:msg] = e.message\n  Rails.logger.info(ctx[:tenant_id])\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("ctx[:tenant_id]", "ctx[:list]")).size
      handed_in = %(def run(e, ctx)\n  ctx[:list].first[:msg] = e.message\n  Rails.logger.info(ctx[:job].to_json)\nend\n)
      assert_equal 1, offenses_for(handed_in).size
    end

    should "keep a field each element was not written to clean when mapped out" do
      source = %(def run(e, rows)\n  rows.each { |row| row[:error] = e.message }\n  Rails.logger.info(rows.map { |row| row[:id] })\n  Rails.logger.info(rows.first[:id])\nend\n)
      assert_empty offenses_for(source)
      assert_equal 2, offenses_for(source.gsub("[:id]", "[:error]")).size
      assert_equal 1, offenses_for(source.sub("rows.map { |row| row[:id] }", "rows.map { |row| row[:id] + row[:error] }")).size
    end

    should "keep a hash's other fields known after a call with no value on each element of one" do
      source = %(def run(job, jobs)\n  work\nrescue => e\n  result = { id: job.id, error: e.message, jobs: jobs }\n  result[:jobs].each { |j| j.fail! }\n  Rails.logger.info(result[:id])\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("result[:id]", "result[:error]")).size
      assert_equal 1, offenses_for(source.sub("j.fail!", "j.fail!(e.message)").sub("result[:id]", "result[:jobs]")).size
    end

    should "flag a log in a block that may run after a later write in the same pass" do
      source = %(def run(items)\n  items.each do |item|\n    note = nil\n    after_commit { Rails.logger.info("failed: \#{note}") }\n    work(item)\n  rescue => e\n    note = e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(source.sub("after_commit {", "item.parts.each {"))
    end

    should "mark only the field mapped in place to messages on a hash whose every write the method holds" do
      source = %(def run(e)\n  record = { errors: [], id: 1 }\n  record[:errors].map!(&:message)\n  Rails.logger.info(record[:id])\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("record[:id]", "record[:errors]")).size
      assert_equal 1, offenses_for(%(def run(record)\n  record[:errors].map!(&:message)\n  Rails.logger.info(record.id)\nend\n)).size
    end

    should "forget a message nested in a field once the field is written over" do
      source = %(def run(e)\n  ctx = { a: {} }\n  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  warn ctx[:a]\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub(%(  ctx[:a] = "done"\n), %(  ctx[:a] = "done" if ok\n))).size
    end

    should "keep a message key in one block from reaching a same-named hash in another" do
      source = %(task :a do\n  seen = {}\n  begin\n    work\n  rescue => e\n    seen.merge!(e.message => 1)\n  end\nend\n\ntask :b do |t, e|\n  seen = { "x" => e.message }\n  seen.each { |key, _| puts key }\nend\n)
      assert_empty offenses_for(source)
    end

    should "keep a message key stored later in a block that builds its hash afresh" do
      source = %(def run(items)\n  items.each do |item|\n    seen = { "x" => item.error.message }\n    seen.each { |key, _| warn key }\n    seen.merge!(item.error.message => 1)\n  end\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub(%(    seen = { "x" => item.error.message }\n), "").sub("  items.each", "  seen = {}\n  items.each")).size
    end

    should "keep a message written into each element after something is appended" do
      source = %(def run(e)\n  rows = load_rows\n  rows.each { |r| r[:error] = e.message }\n  rows << build_row\n  Rails.logger.info(rows.to_json)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "mark the field a collection sits in when its elements are written" do
      [ %(  ctx[:list].first.merge!(error: e.message)\n),
        %(  ctx[:list].each { |c| c[:error] = e.message }\n) ].each do |write|
        source = %(def run(e)\n  ctx = { list: [ {} ], tenant_id: 1 }\n#{write}  Rails.logger.info(ctx[:list].to_json)\nend\n)
        assert_equal 1, offenses_for(source).size, source
        assert_empty offenses_for(source.sub("ctx[:list].to_json", "ctx[:tenant_id]")), source
      end
      assert_equal 1, offenses_for(%(def run(e)\n  ctx = { list: [ {} ], tenant_id: 1 }\n  ctx[:list].each { |c| c.merge!(error: e.message) }\n  Rails.logger.info(ctx[:tenant_id])\nend\n)).size
    end

    should "flag every field of a hash handed in once a merge goes through one of its fields" do
      [ %(ctx[:list].each { |c| c.merge!(error: e.message) }), %(ctx[:list].first.merge!(error: e.message)),
        %(ctx[:run].merge!(error: e.message)) ].each do |write|
        assert_equal 1, offenses_for(%(def run(ctx, e)\n  #{write}\n  Rails.logger.info(ctx[:job].to_json)\nend\n)).size, write
      end
    end

    should "follow fields and values apart only for a hash whose every write the method holds" do
      clears = %(  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  warn ctx.to_s\n)
      values = %(  seen.merge!(e.message => Job.new)\n  seen.each { |_k, job| Rails.logger.info(job.error) }\n)
      { %(  fill(ctx, e)\n#{clears}) => "ctx = { a: {} }",
        %(  ctx[:c] = ctx[:a]\n#{clears}) => "ctx = { a: {}, c: nil }",
        %(  ctx["a"]["b"] = e.message\n  ctx[:a] = "done"\n  warn ctx.to_s\n) => %(ctx = { "a" => {} }),
        %(  fill(seen, e)\n#{values}) => "seen = {}",
        %(  same = seen\n  same.each { |_k, job| job.error = e.message }\n#{values}) => "seen = {}",
        %(  seen.each { |_k, job| job.update(error: e.message) }\n#{values}) => "seen = {}",
        %(  seen.each { |_k, job| job.error = e.message }\n#{values}) => "seen = {}" }.each do |body, start|
        assert_equal 1, offenses_for(%(def run(e)\n  #{start}\n#{body}end\n)).size, body
      end
      assert_empty offenses_for(%(def run(e)\n  ctx = { a: {} }\n#{clears}end\n))
      { %(def run(ctx, e)\n  ctx = { a: {} } unless ctx\n#{clears}end\n) => "a parameter",
        %(def run(e)\n  ctx = { a: errors }\n#{clears}end\n) => "a call in the literal",
        %(def run(e)\n  ctx = { a: {}, c: nil }\n  ctx[:c] = ctx[:a]\n  ctx[:a].map!(&:message)\n  warn ctx[:c].to_s\nend\n) => "a field mapped in place",
        %(def run(e)\n  ctx = { a: {} }\n  same = ctx || {}\n  same[:a][:b] = e.message\n  ctx[:a] = "done"\n  warn same.to_s\nend\n) => "a second name through ||" }.each do |source, shape|
        assert_equal 1, offenses_for(source).size, shape
      end
    end

    should "flag a hash's values written through a field once its keys carry a message" do
      source = %(def run(e)\n  by_msg = {}\n  by_msg[e.message] ||= []\n  by_msg[e.message] << e.backtrace.first\n  by_msg.each { |msg, traces| Rails.logger.info(traces) }\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message key stored after a callback that reads the hash" do
      source = %(def run(e)\n  seen = {}\n  after_commit { seen.each { |key, _| Rails.logger.info(key) } }\n  seen.merge!(e.message => 1)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a message in the default of a fetch mapped out of each element" do
      source = %(def run(rows, e)\n  rows.each { |row| row[:error] = e.message }\n  Rails.logger.info(rows.map { |row| row.fetch(:id, row[:error]) })\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a nested field read through a key that is not a literal" do
      source = %(def run(ctx, e, k)\n  ctx[:a][:b] = e.message\n  Rails.logger.info(ctx[k][:b])\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "follow a message back through a chain of collections written in reverse inside a loop" do
      source = %(def run(e, b, c, d)\n  retries.times do\n    d.each { |w| Rails.logger.info(w) }\n    c.each { |z| d << z }\n    b.each { |y| c << y }\n    b << e.message\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a hash's values written through the value parameter of a block over its pairs" do
      source = %(def run(e, other)\n  seen = {}\n  seen.merge!(e.message => [])\n  seen.each { |_k, list| list << other.message }\n  seen.each { |k, v| Rails.logger.info(v) }\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "keep a field read off an element picked by index clean" do
      source = %(def run(rows, e)\n  rows.each { |r| r[:error] = e.message }\n  Rails.logger.info(rows[0][:id])\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("rows[0][:id]", "rows[0][:error]")).size
    end

    should "flag a message stored as a hash key by ||= and read back over the pairs" do
      source = %(def run(e)\n  seen = {}\n  seen[e.message] ||= 1\n  seen.each { |k, n| warn k }\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_equal 1, offenses_for(source.sub("warn k", "warn n")).size
    end

    should "flag a field that shares an object with the one a message was written into" do
      source = %(def run(e)\n  ctx = { list: [], other: nil }\n  shared = {}\n  ctx[:list] << shared\n  ctx[:other] = shared\n  ctx[:list].first[:msg] = e.message\n  Rails.logger.info(ctx[:other].to_json)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "keep a local clean after a bang call only sends a message" do
      [ %(  client.post!(e.message)\n  Rails.logger.warn("posted to \#{client.host}")\n),
        %(  job.fail!(e.message)\n  Rails.logger.error("job \#{job.id} tenant=\#{job.tenant_id}")\n) ].each do |body|
        assert_empty offenses_for(%(def run(client, job, e)\n#{body}end\n)), body
      end
    end

    should "keep a predicate clean once a merge's keys cannot be named" do
      source = %(def run(run, e)\n  attrs = { error_message: e.message }\n  run.update!(attrs)\n  Rails.logger.info(run.persisted?)\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("run.persisted?", "run.error_message")).size
    end

    should "give a block-local variable none of the collection's elements" do
      source = %(def run(e)\n  lines = [ e.message ]\n  lines.each { |line; scratch| Rails.logger.info(READ) }\nend\n)
      assert_empty offenses_for(source.sub("READ", "scratch"))
      assert_equal 1, offenses_for(source.sub("READ", "line")).size
      pairs = %(def run(e)\n  lines = { error: e.message }\n  lines.each { |line; scratch| Rails.logger.info(READ) }\nend\n)
      assert_empty offenses_for(pairs.sub("READ", "scratch"))
      assert_equal 1, offenses_for(pairs.sub("READ", "line")).size
      nested = %(def run(e)\n  rules = { a: [ [ e.message ], 1 ] }\n  rules.each { |name, (kinds, allowed)| Rails.logger.info(READ) }\nend\n)
      assert_equal 1, offenses_for(nested.sub("READ", "kinds")).size
      assert_empty offenses_for(nested.sub("READ", "allowed"))
    end

    should "follow every item a block unpacks, after a tuple or by number" do
      start = %(def run(r, e)\n  failures = []\n  failures << [ [ r.id, r.name ], e.message ]\n)
      assert_equal 1, offenses_for(%(#{start}  failures.each { |(id, name), msg| Rails.logger.warn(msg) }\nend\n)).size
      numbered = %(def run(r, e)\n  failures = []\n  failures << [ r.id, e.message ]\n  failures.each { Rails.logger.warn(_2) }\nend\n)
      assert_equal 1, offenses_for(numbered).size
    end

    should "flag a key deep_merge! or reverse_merge! put a message in" do
      %w[merge! deep_merge! reverse_merge!].each do |merge|
        source = %(def run(e)\n  seen = {}\n  seen.#{merge}(e.message => 1)\n  seen.each { |k, n| Rails.logger.warn(k) }\nend\n)
        assert_equal 1, offenses_for(source).size, merge
      end
    end

    should "count a name as an attribute only while every write of it went through one" do
      reassigned = %(def run(row, e)\n  row.error = e.message\n  row = build_row\n  row[:error] = e.message\n  Rails.logger.info(row.each_value.to_a)\nend\n)
      assert_equal 1, offenses_for(reassigned).size
      mixed = %(def run(row, e)\n  row.error = e.message\n  row[:error] = e.message\n  Rails.logger.info(row.each_value.to_a)\nend\n)
      assert_equal 1, offenses_for(mixed).size
      assert_empty offenses_for(%(def run(row, e)\n  row.error = e.message\n  Rails.logger.info(row.status)\nend\n))
    end

    should "flag a field's to_s used as a second name for it" do
      source = %(def run(e, id)\n  ctx = { a: {}, c: nil }\n  ctx[:c] = "seed \#{id}"\n  same = ctx[:c].to_s\n) +
               %(  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  same << e.message\n  Rails.logger.warn(ctx.to_s)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a field's as_json used as a second name for it" do
      source = %(def run(e, id)\n  ctx = { a: {}, c: nil }\n  ctx[:c] = "seed \#{id}"\n  same = ctx[:c].as_json\n) +
               %(  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  same << e.message\n  Rails.logger.warn(ctx.to_s)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a field a counting read's block changes before another field is cleared" do
      clears = %(  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  warn ctx.to_s\nend\n)
      %w[any? none? count].each do |read|
        source = %(def run(e)\n  ctx = { a: {}, c: [ [] ] }\n  ctx[:c].#{read} { |items| items << e.message }\n) + clears
        assert_equal 1, offenses_for(source).size, read
      end
      assert_empty offenses_for(%(def run(e)\n  ctx = { a: {}, c: [ [] ] }\n  ctx[:c].any?\n) + clears)
    end

    should "flag a field write whose result is kept as a second name for the field" do
      clears = %(  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  same << e.message\n  warn ctx.to_s\nend\n)
      [ %(same = ctx.store(:c, [])), %(same = (ctx[:c] = [])) ].each do |write|
        assert_equal 1, offenses_for(%(def run(e)\n  ctx = { a: {}, c: [] }\n  #{write}\n) + clears).size, write
      end
      assert_empty offenses_for(%(def run(e)\n  ctx = { a: {}, c: [] }\n  ctx.store(:c, [])\n  ctx[:a][:b] = e.message\n  ctx[:a] = "done"\n  warn ctx.to_s\nend\n))
    end

    should "flag a field op-assigned an object another field shares" do
      source = %(def run(errors)\n  ctx = { a: nil, b: nil }\n  ctx[:a] ||= errors\n  ctx[:b] ||= errors\n) +
               %(  ctx[:a].map!(&:message)\n  Rails.logger.info(ctx[:b].to_json)\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag a hash's own readers after update merged a message into it" do
      %w[each_value.to_a each_pair.to_a enum_for.to_a to_model sole].each do |read|
        source = %(def run(payload, e)\n  payload.update(error: e.message)\n  Rails.logger.info(payload.#{read})\nend\n)
        assert_equal 1, offenses_for(source).size, read
      end
      source = %(def run(record, e)\n  record.update!(error_message: e.message)\n  Rails.logger.info(record.status)\nend\n)
      assert_empty offenses_for(source)
    end

    should "read a multiple assignment's targets as they were while its right-hand side runs" do
      [ %(def run(record, e)\n  record.last_error = "ready"\n  record.last_error, x = (Rails.logger.info(record.last_error); [ e.message, 1 ])\n  x\nend\n),
        %(def run(e)\n  msg = "ready"\n  msg, x = (Rails.logger.info(msg); [ e.message, 1 ])\n  x\nend\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "follow an attribute set by or-assign as one set by a setter" do
      source = %(def run(record, e)\n  record.last_error ||= e.message\n  Rails.logger.info(READ)\nend\n)
      assert_equal 1, offenses_for(source.sub("READ", "record.last_error")).size
      assert_empty offenses_for(source.sub("READ", "record.status"))
    end

    should "read the keys a bulk attributes setter names" do
      source = %(def run(record, e)\n  record.attributes = { last_error: e.message }\n  Rails.logger.warn(READ)\nend\n)
      assert_equal 1, offenses_for(source.sub("READ", "record.last_error")).size
      assert_empty offenses_for(source.sub("READ", "record.status"))
    end

    should "leave a key a merge adds clean when only its collision block names a message" do
      %w[merge! deep_merge! update].each do |merge|
        source = %(def run(e)\n  ctx = { a: 1 }\n  ctx.#{merge}(b: 2) { |_k, _a, _b| e.message }\n  Rails.logger.warn(ctx[:b])\nend\n)
        assert_empty offenses_for(source), merge
      end
    end

    should "flag a written attribute read through a reader that hands back the record" do
      [ %(def run(record, e)\n  record.update!(last_error: e.message)\n  Rails.logger.info(record.decorate.last_error)\nend\n),
        %(def run(e)\n  jobs = Job.failed\n  jobs.update(last_error: e.message)\n  Rails.logger.info(jobs.second.last_error)\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      assert_empty offenses_for(%(def run(record, e)\n  record.update!(last_error: e.message)\n  Rails.logger.info(record.decorate.status)\nend\n))
    end

    should "flag a read off the record a reader hands back that names the written attribute" do
      source = %(def run(record, e)\n  record.update!(last_error: e.message)\n  Rails.logger.info("x \#{READ}")\nend\n)
      [ "record.decorate[:last_error]", "record.all.pluck(:last_error)", "record.all.first.last_error" ].each do |read|
        assert_equal 1, offenses_for(source.sub("READ", read)).size, read
      end
      [ "record.status.to_s", "record.decorate.status.size", "record.attempts.to_i", "record.created_at.to_fs(:db)",
        "record.duration.round(2)", "record.items.map(&:id)", "!record.active?", "record.status == 'failed'",
        "record.person.id" ].each { assert_empty offenses_for(source.sub("READ", it)), it }
    end

    should "let a predicate through after a named write, as after an unnamed one" do
      source = %(def run(record, e)\n  record.update!(error_message: e.message)\n  Rails.logger.info("failed=\#{READ}")\nend\n)
      assert_empty offenses_for(source.sub("READ", "record.failed?"))
      assert_equal 1, offenses_for(source.sub("READ", "record.error_message?")).size
    end

    should "keep what a field held when a merge's collision block can return it" do
      %w[merge! update deep_merge!].each do |merge|
        source = %(def run(e)\n  ctx = { error: nil }\n  ctx[:error] = e.message\n  ctx.#{merge}(error: "x") { |_k, old, _new| old }\n  Rails.logger.info(ctx[:error])\nend\n)
        assert_equal 1, offenses_for(source).size, merge
      end
    end

    should "follow a later write into a block that runs after it, as a subscriber or an exit hook" do
      [ %(ActiveSupport::Notifications.subscribe("x") { Rails.logger.info(msg) }),
        %(at_exit { Rails.logger.info(msg) }), %(Thread.start { Rails.logger.info(msg) }),
        %(trap("TERM") { Rails.logger.info(msg) }), %(Fiber.new { Rails.logger.info(msg) }) ].each do |block|
        source = %(def run(e)\n  msg = nil\n  #{block}\n  msg = e.message\nend\n)
        assert_equal 1, offenses_for(source).size, block
      end
      assert_empty offenses_for(%(def run(e)\n  msg = nil\n  [ 1 ].each { Rails.logger.info(msg) }\n  msg = e.message\nend\n))
    end

    should "keep a method defined beside one whose readings never settle as it is" do
      source = %(def build\n  Class.new do\n    def bad(e)\n      x = [ e.message ]\n      x.each { |l| x << l }\n) +
               %(      Rails.logger.info(x)\n    end\n\n    def good\n      n = 1\n      Rails.logger.info("n=\#{n}")\n    end\n  end\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "read what an attribute held while its setter's right-hand side runs" do
      source = %(def run(record, e)\n  record.last_error = "ready"\n  record.last_error = begin\n) +
               %(    Rails.logger.info(record.last_error)\n    e.message\n  end\n  Rails.logger.info(READ)\nend\n)
      assert_equal 1, offenses_for(source.sub("READ", "record.last_error")).size
    end

    should "follow each key of deep_merge! and reverse_merge! on a local hash" do
      %w[deep_merge! reverse_merge!].each do |merge|
        source = %(def run(e)\n  ctx = { id: 1 }\n  ctx.#{merge}(error: e.message)\n  Rails.logger.warn(READ)\nend\n)
        assert_empty offenses_for(source.sub("READ", "ctx[:id]")), merge
        %w[ctx[:error] ctx.to_json].each { assert_equal 1, offenses_for(source.sub("READ", it)).size, "#{merge} #{it}" }
      end
      kept = %(def run(e)\n  ctx = { error: e.message }\n  ctx.reverse_merge!(error: "x")\n  Rails.logger.warn(ctx[:error])\nend\n)
      assert_equal 1, offenses_for(kept).size
    end

    should "flag a hash handed in read whole after update merges a message into it" do
      %w[payload.entries payload.to_query payload.values payload.invert payload.with_indifferent_access
         payload.deep_symbolize_keys].each do |read|
        assert_equal 1, offenses_for(%(def run(payload, e)\n  payload.update(error: e.message)\n  Rails.logger.info("x=\#{#{read}}")\nend\n)).size, read
      end
    end

    should "keep another attribute of a record clean after a message is written to one by name" do
      [ %(  publication.update!(status: :failed, error_message: e.message)\n),
        %(  publication.update(status: :failed, error_message: e.message)\n),
        %(  publication.status = :failed\n  publication.error_message = e.message\n) ].each do |write|
        source = %(def run(publication, e)\n#{write}  Rails.logger.error("publish failed status=\#{publication.status}")\nend\n)
        assert_empty offenses_for(source), write
        assert_empty offenses_for(source.sub("publication.status}", "publication.tenant.id}")), write
        %w[publication.error_message publication.to_json publication.attributes publication publication.reload.error_message
           publication.dup publication.error_message_in_database publication.saved_change_to_error_message
           publication.changes_to_save publication.pretty_inspect publication.instance_values
           publication.to_options].each do |read|
          assert_equal 1, offenses_for(source.sub("publication.status}", "#{read}}")).size, "#{write} #{read}"
        end
      end
    end

    should "flag an attribute read back after a setter wrote a message to it" do
      source = %(def run(record, e)\n  record.last_error = e.message\n  Rails.logger.warn(record.last_error)\nend\n)
      assert_equal 1, offenses_for(source).size
      assert_empty offenses_for(source.sub("warn(record.last_error)", "warn(record.id)"))
    end

    should "flag a hash handed in once a call has changed it in place with a message" do
      %w[deep_merge! update reverse_merge!].each do |call|
        source = %(def run(ctx, e)\n  ctx.#{call}(error: e.message)\n  Rails.logger.info(ctx.to_json)\nend\n)
        assert_equal 1, offenses_for(source).size, call
        assert_empty offenses_for(source.sub("ctx.to_json", "ctx[:tenant_id]")), call
      end
    end

    should "flag any item of a tuple a block unpacks from a collection holding a message" do
      [ %(def run(record, e)\n  failures = []\n  failures << [record.id, e.message]\n  failures.each { |id, msg| Rails.logger.warn(msg) }\nend\n),
        %(def run(record, e)\n  failures = []\n  failures << [record.id, e.message]\n  failures.each_with_index { |(id, msg), i| Rails.logger.warn(msg) }\nend\n) ].each do |source|
        assert_equal 1, offenses_for(source).size, source
      end
      indexed = %(def run(e)\n  failures = [e.message]\n  failures.each_with_index { |msg, i| Rails.logger.warn(i) }\nend\n)
      assert_empty offenses_for(indexed)
    end

    should "flag what any reading gave when the readings never settle" do
      cycling = Class.new(RuboCop::Cop::Espalia::LogsCarryNoMessages) do
        def self.name = RuboCop::Cop::Espalia::LogsCarryNoMessages.name

        def settled(list)
          @settling = true
          super
        end

        def record(node, events)
          @reading = @reading.to_i + 1 if node.equal?(processed_source.ast)
          return super if @settling || (@reading % 3).zero?

          weak = @reading % 3 == 1 ? nil : :none
          super(node, found = [])
          events.concat(found.map { it.merge(kind: weak, fields: it[:fields].is_a?(Hash) ? it[:fields].transform_values { weak } : it[:fields]) })
        end
      end
      sources = [ %(  note = e.message\n  Rails.logger.info(note)\n),
                  %(  h = { a: e.message }\n  Rails.logger.info(h[:a])\n),
                  %(  seen = {}\n  seen[e.message] ||= 1\n  seen.each { |k, _| warn k }\n) ]
      sources.product([ 0, 1, 2 ]).each do |body, pad|
        source = %(def run(e)\n#{"  pad = 1\n" * pad}#{body}end\n)
        report = RuboCop::Cop::Commissioner.new([ cycling.new ]).investigate(RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f))
        assert_empty report.errors
        assert_equal 1, report.offenses.size, source
      end
    end

    should "read a method a fixed number of times however long the chain a loop passes a message along" do
      counting = Class.new(RuboCop::Cop::Espalia::LogsCarryNoMessages) do
        def self.name = RuboCop::Cop::Espalia::LogsCarryNoMessages.name

        attr_reader :readings

        def record(node, events)
          @readings = @readings.to_i + 1 if node.equal?(processed_source.ast)
          super
        end
      end
      [ 5, 40 ].each do |length|
        chain = (1..length).map { "    v#{it} = v#{it - 1}" }.join("\n")
        source = %(def run(items, e)\n#{(0..length).map { "  v#{it} = nil" }.join("\n")}\n  items.each do |i|\n    v0 = v#{length}\n#{chain}\n    v#{length} = e.message if i\n  end\n  Rails.logger.info(v1)\nend\n)
        cop = counting.new
        report = RuboCop::Cop::Commissioner.new([ cop ]).investigate(RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f))
        assert_equal 1, report.offenses.size, length
        assert_operator cop.readings, :<=, 7, length
      end
    end

    should "keep the blocks beside one whose readings never settle as they are" do
      chain = (1..40).map { "    v#{it} = v#{it - 1}" }.join("\n")
      hard = %(task :a do\n#{(0..40).map { "  v#{it} = nil" }.join("\n")}\n  items.each do |i|\n    v0 = v40\n#{chain}\n    v40 = e.message if i\n  end\n  Rails.logger.info(v1)\nend\n)
      ok = %(\ntask :b do\n  count = rows.size\n  puts count\nend\n)
      assert_equal 1, offenses_for(hard + ok).size
    end

    should "keep the methods beside one whose readings never settle as they are" do
      chain = (1..40).map { "    v#{it} = v#{it - 1}" }.join("\n")
      hard = %(def run(items, e)\n#{(0..40).map { "  v#{it} = nil" }.join("\n")}\n  items.each do |i|\n    v0 = v40\n#{chain}\n    v40 = e.message if i\n  end\n  Rails.logger.info(v1)\nend\n)
      ok = %(\ndef ok\n  n = 1\n  Rails.logger.info("n=\#{n}")\nend\n)
      assert_equal 1, offenses_for(hard).size
      assert_equal 1, offenses_for(hard + ok).size
    end

    should "flag only the fields a merge names on a record the cop does not follow" do
      source = %(def run(publication, e)\n  publication.update!(status: :failed, error_message: e.message)\n  Rails.logger.error("x \#{publication.id}")\nend\n)
      assert_empty offenses_for(source)
      assert_equal 1, offenses_for(source.sub("publication.id", "publication.error_message")).size
      assert_equal 1, offenses_for(source.sub("publication.id", "publication.inspect")).size
    end

    should "flag any read but an id or a shape once a merge's keys cannot be named" do
      source = %(def run(ctx, key, e)\n  ctx.update(key => e.message)\n  Rails.logger.info(READ)\nend\n)
      %w[ctx.id ctx.uuid ctx.size ctx.empty?].each { assert_empty offenses_for(source.sub("READ", it)), it }
      %w[ctx[:tenant_id] ctx.tenant_id ctx.to_json ctx.fetch(:id)].each do |read|
        assert_equal 1, offenses_for(source.sub("READ", read)).size, read
      end
    end

    should "let a count or a predicate given a block through once a merge's keys cannot be named" do
      source = %(def run(ctx, key, e)\n  ctx.update(key => e.message)\n  Rails.logger.info(READ)\nend\n)
      [ "ctx.count { |_k, v| v }", "ctx.any? { |_k, v| v }", "ctx.none? { |_k, v| v }", "ctx.all? { |_k, v| v }",
        "ctx.any? { |_k, v| v.each { |x| break x } }", "ctx.any? { |_k, v| loop { break v } }",
        "ctx.any? { |_k, v| while v do break v end }" ].each do |read|
        assert_empty offenses_for(source.sub("READ", read)), read
      end
      [ "ctx.select { |_k, v| v }", "ctx.find { |_k, v| v }", "ctx.map { |_k, v| v }",
        "ctx.any? { |_k, v| break v if v }", "ctx.count { |_k, v| break v }" ].each do |read|
        assert_equal 1, offenses_for(source.sub("READ", read)).size, read
      end
    end

    should "flag what a local holds as well as what an unnamed merge put in it" do
      source = %(def run(ctx, key, e)\n  ctx.update(key => e)\n  ctx << e.message\n  Rails.logger.info("\#{ctx.first.upcase}")\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "flag any item of a tuple a block unpacks however deep" do
      source = %(def run(rows)\n  rows.each_with_index { |(a, (b, (c, d))), i| Rails.logger.warn(d) }\nend\n)
      assert_equal 1, offenses_for(source.sub("def run(rows)\n", "def run(rows, e)\n  rows = [ [ 1, [ 2, [ 3, e.message ] ] ] ]\n")).size
    end

    should "flag a spilled or kept read of a local an unnamed merge wrote to" do
      [ %(ctx.update(key => e)\n  Rails.logger.info("failed: " + ctx.to_s)),
        %(ctx.update(key => e)\n  ctx << e.message\n  Rails.logger.info(ctx.to_sentence.upcase)),
        %(ctx.update(key => e)\n  Rails.logger.info(ctx.to_sentence.upcase)) ].each do |body|
        assert_equal 1, offenses_for(%(def run(ctx, key, e)\n  #{body}\nend\n)).size, body
      end
    end

    should "flag any field once a call that is no merge takes a message" do
      source = %(def run(job, e)\n  job.fail!(reason: e.message)\n  Rails.logger.error("x \#{READ}")\nend\n)
      %w[job[:last_error] job.fetch(:error) job.dig(:error) job.last_error].each do |read|
        assert_equal 1, offenses_for(source.sub("READ", read)).size, read
      end
      assert_empty offenses_for(source.sub("READ", "job.id"))
    end

    should "flag another field of a hash once a record in it takes a message" do
      source = %(def run(ctx, e)\n  ctx[:run].update!(last_error: e.message)\n  Rails.logger.info("x \#{ctx[:job]}")\nend\n)
      assert_equal 1, offenses_for(source).size
    end

    should "pass an error read back out of an unnamed merge to describe, and flag it rendered" do
      source = %(def run(failures, key, e)\n  failures.update(key => e)\n  READ\nend\n)
      assert_empty offenses_for(source.sub("READ", %(Rails.logger.warn(ErrorReportLog.describe(failures.values.first)))))
      [ %(ErrorReportLog.describe(failures.values.find { it.retryable? })),
        %(failures.values.each { |err| Rails.logger.warn(ErrorReportLog.describe(err)) }) ].each do |read|
        assert_empty offenses_for(source.sub("READ", read)), read
      end
      %w[failures.values.to_sentence failures.values.to_json failures.to_a.to_sentence].each do |read|
        assert_equal 1, offenses_for(source.sub("READ", "Rails.logger.warn(#{read})")).size, read
      end
    end

    should "flag an error an element call hands back out of an unnamed merge, and pass it to describe" do
      source = %(def run(failures, key, e)\n  failures.update(key => e)\n  READ\nend\n)
      %w[sort_by(&:class).first find_all(&:retryable?).last take_while(&:retryable?).first
         drop_while(&:retryable?).first].each do |call|
        assert_equal 1, offenses_for(source.sub("READ", "Rails.logger.warn(failures.values.#{call}.to_s)")).size, call
        assert_empty offenses_for(source.sub("READ", "Rails.logger.warn(ErrorReportLog.describe(failures.values.#{call}))")), call
      end
      %w[errors.sort_by(&:class).first.to_s errors.sort_by(&:class).last.message].each do |read|
        assert_equal 1, offenses_for(%(def run(e)\n  errors = [ e ]\n  Rails.logger.warn(#{read})\nend\n)).size, read
      end
      assert_empty offenses_for(%(def run(e)\n  errors = [ e ]\n  Rails.logger.warn(errors.sort_by(&:class).first.class.name)\nend\n))
    end

    should "judge a key off a select or first(n) chain as before, as its keys may come from a hash merged in" do
      source = %(def run(e)\n  other = { e.message => e }\n  failures = {}\n  failures.update(other)\n  CHAIN.each { |msg, err| Rails.logger.info("m=\#{msg}") }\nend\n)
      %w[failures.select(&:first) failures.to_a failures.first(3)].each do |chain|
        assert_equal 1, offenses_for(source.sub("CHAIN", chain)).size, chain
      end
    end

    should "read a key and a value off the pairs sort_by or find_all hands on" do
      source = %(def run(rows, e)\n  failures = {}\n  rows.each { |row| failures[row.id] = e }\n  CHAIN.each { |id, err| LOG }\nend\n)
      [ "failures.sort_by { |id, _| id }", "failures.find_all { |id, _| id }", "failures.select { |id, _| id }.sort_by(&:first)",
        "failures.sort_by(&:first).first(3)" ].each do |chain|
        with_chain = source.sub("CHAIN", chain)
        assert_empty offenses_for(with_chain.sub("LOG", %(Rails.logger.info("id=\#{id}")))), chain
        assert_equal 1, offenses_for(with_chain.sub("LOG", %(Rails.logger.info(err.message)))).size, chain
      end
      [ "failures.sort_by(&:first).max_by(&:last)", "failures.sort_by(&:first).find(&:last)",
        "failures.sort_by(&:first).sample(random: rng)", "failures.sort_by(&:first).find(-> { [] }) { |_, v| v }" ].each do |chain|
        assert_equal 1, offenses_for(source.sub("CHAIN", chain).sub("LOG", %(Rails.logger.info("id=\#{id}")))).size, chain
      end
    end

    should "flag a message held in a local and handed to describe" do
      assert_equal 1, offenses_for(%(def run(e)\n  msg = e.message\n  Rails.logger.warn("x \#{ErrorReportLog.describe(msg)}")\nend\n)).size
    end

    should "check a file whose merge takes two arguments or whose map block fetches with no receiver" do
      [ %(def run(ctx, defaults, e)\n  ctx.update(defaults, error: e.message)\n  Rails.logger.info(ctx.to_json)\nend\n),
        %(def run(e)\n  keys = [ e.message ]\n  keys.map { |k| fetch(:default) }\n  Rails.logger.info(keys.map { |k| fetch(:k) })\nend\n) ].each do |source|
        report = RuboCop::Cop::Commissioner.new([ RuboCop::Cop::Espalia::LogsCarryNoMessages.new ], raise_error: true)
                                           .investigate(RuboCop::ProcessedSource.new(source, RUBY_VERSION.to_f))
        assert_equal 1, report.offenses.size, source
      end
    end

    should "flag a field once the elements in it are mapped in place to messages" do
      assert_equal 1, offenses_for(%(def run(ctx)\n  ctx[:list].each { |r| r.map!(&:message) }\n  Rails.logger.info(ctx[:list].to_json)\nend\n)).size
    end

    should "flag every field once a merge lands under a key that is not a literal" do
      [ %(ctx[which].merge!(error: e.message)), %(ctx[which][:list].each { |c| c.merge!(error: e.message) }) ].each do |write|
        assert_equal 1, offenses_for(%(def run(ctx, which, e)\n  #{write}\n  Rails.logger.info(ctx[:primary].to_json)\nend\n)).size, write
      end
    end

    should "flag a hash's other fields once update takes a message through one" do
      assert_equal 1, offenses_for(%(def run(ctx, e)\n  ctx[:run].update(last_error: e.message)\n  Rails.logger.info("x \#{ctx[:job]}")\nend\n)).size
    end

    should "follow a value parameter once the keys carry a message and a value holds an error" do
      assert_equal 1, offenses_for(%(def run(e)\n  seen = {}\n  seen[e.message] = [ e ]\n  seen.each { |_k, errs| Rails.logger.warn(errs.join(", ")) }\nend\n)).size
    end

    should "keep a message under a symbol key when a string key of the same name is written over" do
      assert_equal 1, offenses_for(%(def run(e)\n  ctx = { a: {} }\n  ctx[:a][:b] = e.message\n  ctx["a"] = "done"\n  warn ctx[:a].to_s\nend\n)).size
    end

    should "keep the reads that stay clean after an unnamed merge to a short list" do
      assert_equal %i[id uuid class size length count empty? any? none? nil? present? blank?],
                   RuboCop::Cop::Espalia::LogsCarryNoMessages::UNNAMED_SAFE_READS
    end

    should "keep a carried value inside the block or task it was set in" do
      assert_empty offenses_for(%(task :a do\n  msg = e.message\nend\n\ntask :b do |msg|\n  puts msg\nend\n))
      assert_equal 1, offenses_for(%(task :a do\n  msg = e.message\n  puts msg\nend\n)).size
    end
  end

  context "console lines that write classes and ids" do
    should "accept an error named through ErrorReportLog.describe or by class" do
      [ %(e = nil\nabort ErrorReportLog.describe(e)\n), %(e = nil\nputs "\#{e.class.name} at \#{ErrorReportLog.location_of(e)}"\n),
        %(e = nil\n$stderr.puts(e.class)\n) ].each do |source|
        assert_empty offenses_for(source), source
      end
    end

    should "leave a write on another object alone" do
      assert_empty offenses_for(%(file.write(e.message)\nFile.write(path, e.message)\nresult.print(e.message)\n))
    end
  end

  context "log lines that write classes, ids and counts" do
    should "accept the error class and ids" do
      assert_empty offenses_for(%(Rails.logger.warn("[slack] failed tenant=\#{tenant.id}: \#{e.class.name}")\n))
    end

    should "accept an exception's class and log label" do
      source = %(e = nil\nRails.logger.warn("x \#{e.class} \#{e.class.name} \#{e.log_label}")\n)
      assert_empty offenses_for(source)
    end

    should "accept an error named through ErrorReportLog.describe" do
      %w[e ex err error exception].each do |name|
        source = %(#{name} = nil\nRails.logger.warn("[slack] failed tenant=\#{tenant.id}: \#{ErrorReportLog.describe(#{name})}")\n)
        assert_empty offenses_for(source), name
      end
    end

    should "accept ErrorReportLog.describe in the block form" do
      assert_empty offenses_for(%(e = nil\nRails.logger.info { "x \#{ErrorReportLog.describe(e)}" }\n))
    end

    should "accept a variable with another name" do
      assert_empty offenses_for(%(count = 1\nRails.logger.warn("x \#{count}")\n))
    end

    should "accept a count" do
      assert_empty offenses_for(%(Rails.logger.warn("[hris] \#{titles.size} titles skipped")\n))
    end

    should "leave calls that are not log lines alone" do
      assert_empty offenses_for(%(flash[:alert] = e.message\nresult.warn(e.message)\n))
    end
  end
end
