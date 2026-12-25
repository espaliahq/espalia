# frozen_string_literal: true

namespace :deploy do
  # Rails' db:abort_if_pending_migrations opens a Migrator, which creates
  # schema_migrations and ar_internal_metadata on any database without them.
  # Web's db:prepare then reads that database as set up and skips its schema
  # load, so a check that runs before web's pre-deploy must only read.
  desc "Exit 1 while a database has a pending migration or can't be reached yet; creates nothing"
  task abort_if_pending_migrations: "db:load_config" do
    not_ready = []
    ActiveRecord::Tasks::DatabaseTasks.with_temporary_pool_for_each do |pool|
      pending = pool.migration_context.pending_migration_versions
      not_ready << "#{pool.db_config.name}: #{pending.size} pending, first #{pending.min}" if pending.any?
    rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished => e
      not_ready << "#{pool.db_config.name}: not reachable yet (#{e.class.name})"
    end
    abort([ "Not ready to go live:", *not_ready ].join("\n")) if not_ready.any?
    puts "No migrations pending"
  end
end
