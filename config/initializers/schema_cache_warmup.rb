# Warm a web process from the schema cache dump before Puma serves.
#
# `bin/docker-entrypoint` dumps the schema cache right after `db:prepare`
# (syrus:schema_cache:dump). `rails server` loads the application -- and runs
# after_initialize -- before Puma binds, so the readiness probe (`/up`) only
# answers once every cached model has its attribute methods. See
# Syrus::SchemaCache for why Rails' own eager definition (which requires
# turning the schema version check off) is not used instead.
#
# Only production servers with eager loading: development and test may still
# change the schema under a running process, and consoles, rake tasks and
# job workers have no readiness probe to protect.
require "syrus/schema_cache"

Rails.application.config.after_initialize do |app|
  next unless app.config.eager_load && !Rails.env.local? && defined?(Rails::Server)

  ActiveSupport.on_load(:active_record) do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    warmed = Syrus::SchemaCache.warm!
    elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    Rails.logger.info("[schema_cache] warmed #{warmed} models from the schema cache dump in #{elapsed_ms}ms")
  end
end
