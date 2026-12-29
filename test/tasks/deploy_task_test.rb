# frozen_string_literal: true

require "test_helper"
require "open3"

# Runs deploy:abort_if_pending_migrations, the check the worker's pre-deploy
# waits on, against a throwaway database in each state a release can find one:
# not created, empty, unmigrated, part-migrated and fully migrated.
class DeployTaskTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    @server = config.slice(:host, :port, :username, :password).compact
    @probe = "growth_os_predeploy_probe_#{Process.pid}_#{SecureRandom.hex(3)}"
  end

  teardown { admin { it.exec("DROP DATABASE IF EXISTS #{@probe}") } }

  should "count a database with no migrations run as pending, and create no table in it" do
    admin { it.exec("CREATE DATABASE #{@probe}") }

    out, status = check

    assert_not status.success?, out
    assert_match(/no schema loaded yet/, out)
    assert_empty tables_in_probe, "web's db:prepare must still find the database empty and load its schema"
  end

  should "count an empty database with no migrations, like the queue's, as not ready" do
    admin { it.exec("CREATE DATABASE #{@probe}") }

    out, status = check(migrations_paths: Dir.mktmpdir)

    assert_equal 1, status.exitstatus, out
    assert_match(/no schema loaded yet/, out)
    assert_empty tables_in_probe
  end

  should "count a loaded schema with migrations still to run as pending" do
    admin { it.exec("CREATE DATABASE #{@probe}") }
    PG.connect(**pg_params(@probe)).tap { it.exec("CREATE TABLE schema_migrations (version varchar PRIMARY KEY)") }.close

    out, status = check

    assert_equal 1, status.exitstatus, out
    assert_match(/pending, first \d+/, out)
  end

  should "count a database not created yet as not ready, so the wait goes on" do
    out, status = check

    assert_equal 1, status.exitstatus, out
    assert_match(/not reachable yet \(ActiveRecord::NoDatabaseError\)/, out)
  end

  should "pass once every migration has run" do
    out, status = check(ActiveRecord::Base.connection_db_config.database)

    assert status.success?, out
    assert_match(/No migrations pending/, out)
  end

  private

  def check(database = @probe, migrations_paths: nil)
    url = url(database)
    url += "?migrations_paths=#{migrations_paths}" if migrations_paths
    Open3.capture2e({ "RAILS_ENV" => "test", "DATABASE_URL" => url },
      "bin/rails", "deploy:abort_if_pending_migrations", chdir: Rails.root.to_s)
  end

  def url(database)
    user = [ @server[:username], @server[:password] ].compact.map { ERB::Util.url_encode(it.to_s) }.join(":")
    "postgres://#{user}@#{@server.fetch(:host, "localhost")}:#{@server.fetch(:port, 5432)}/#{database}"
  end

  def admin
    connection = PG.connect(**pg_params("postgres"))
    yield connection
  ensure
    connection&.close
  end

  def tables_in_probe
    connection = PG.connect(**pg_params(@probe))
    connection.exec("SELECT tablename FROM pg_tables WHERE schemaname = 'public'").column_values(0)
  ensure
    connection&.close
  end

  def pg_params(dbname)
    { host: @server[:host], port: @server[:port], user: @server[:username], password: @server[:password], dbname: }.compact
  end
end
