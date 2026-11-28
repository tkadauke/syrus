# frozen_string_literal: true

require "fileutils"

module Syrus
  # Warm web boot through Active Record's schema cache dump.
  #
  # Without a dump, a fresh web process learns each model's columns, primary
  # key and indexes lazily, one round of SCHEMA queries per model, on the
  # first requests that touch it. A new pod's first requests paid for dozens
  # of those against MySQL.
  #
  # The dump cannot be baked at image build time: the build has no MySQL, and
  # a cache dumped from SQLite would hand SQLite column metadata to the MySQL
  # adapter. Instead the web container dumps it (`dump!`) from the live
  # database in the same Rails process that just ran `db:prepare`, so the
  # file describes exactly the schema the migrations left behind. Rails then
  # loads it per database (`db/schema_cache.yml` for primary,
  # `db/<name>_schema_cache.yml` for queue, cache and cable).
  #
  # Rails keeps `check_schema_cache_dump_version` on: loading a dump compares
  # its schema version with the database's and ignores a stale file, falling
  # back to lazy loading. That covers a migration a newer pod applies while
  # this one runs, and a container restart that reuses an old file.
  #
  # `warm!` runs while `rails server` boots, before Puma accepts its first
  # request: it loads the dump (one version query per database) and defines
  # attribute methods for every model the dump covers. It never fails boot --
  # a database that is unreachable here just leaves the lazy path in place,
  # and nothing about readiness depends on the database afterwards.
  module SchemaCache
    module_function

    # Dumps the schema cache of every database whose schema Rails manages.
    # A database whose dump fails has its file removed, so no older dump can
    # outlive the failure.
    def dump!(env: ActiveRecord::Tasks::DatabaseTasks.env, io: $stderr)
      dumped = []
      dumpable_configs(env).each do |db_config|
        filename = ActiveRecord::Tasks::DatabaseTasks.cache_dump_filename(db_config)
        begin
          ActiveRecord::Tasks::DatabaseTasks.with_temporary_pool_for_each(env: env, name: db_config.name) do |pool|
            ActiveRecord::Tasks::DatabaseTasks.dump_schema_cache(pool, filename)
          end
          dumped << filename
        rescue StandardError => e
          FileUtils.rm_f(filename)
          io.puts "[schema_cache] skipped #{db_config.name}: #{e.class}: #{e.message}"
        end
      end
      dumped
    end

    # The search database is excluded: it is a per-pod SQLite file prepared
    # after `db:prepare` (`syrus:prepare_search`) and declares
    # `schema_dump: false`, so Rails does not manage its schema files.
    def dumpable_configs(env)
      ActiveRecord::Base.configurations.configs_for(env_name: env).select do |db_config|
        db_config.database_tasks? && db_config.schema_dump
      end
    end

    # Returns the number of models whose attribute methods were defined from
    # the dump.
    def warm!(models: ActiveRecord::Base.descendants, io: $stderr)
      warmed = 0
      models.each do |model|
        next if model.abstract_class? || !model.table_name

        reflection = model.connection_pool.schema_reflection
        model.connection_pool.schema_cache.load!
        next unless reflection.cached?(model.table_name)

        model.define_attribute_methods
        warmed += 1
      rescue StandardError => e
        io.puts "[schema_cache] could not warm #{model.name}: #{e.class}: #{e.message}"
      end
      warmed
    end
  end
end
