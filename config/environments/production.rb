require "active_support/core_ext/integer/time"
require_relative "../../lib/syrus/production_allowed_hosts"
require_relative "../active_record_encryption"
require_relative "../retention_archive_storage"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.
  env_boolean = ->(key, default) { ActiveModel::Type::Boolean.new.cast(ENV.fetch(key, default)) }
  app_host = ENV.fetch("SYRUS_APP_HOST")
  allowed_hosts = Syrus::ProductionAllowedHosts.resolve(
    app_host: app_host,
    raw_allowed_hosts: ENV["SYRUS_ALLOWED_HOSTS"]
  )
  allowed_hosts_env_blank = Syrus::ProductionAllowedHosts.blank_env?

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot for better performance and memory savings (ignored by Rake tasks).
  config.eager_load = true

  # Full error reports are disabled.
  config.consider_all_requests_local = false

  # Turn on fragment caching in view templates.
  config.action_controller.perform_caching = true

  # Cache assets for far-future expiry since they are all digest stamped.
  config.public_file_server.headers = { "cache-control" => "public, max-age=#{1.year.to_i}" }

  # Store uploaded files via an S3-compatible API.
  # See config/storage.yml#minio. Env vars (S3_ENDPOINT, S3_BUCKET,
  # S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY) must be configured for
  # both web and worker processes.
  # Single-host SQLite "local mode" stores attachments on the persisted data
  # volume instead of S3/MinIO.
  config.active_storage.service = ENV["SYRUS_SQLITE"].present? ? :local_volume : :minio

  # Retention archives (RetentionArchive#archive_file) default to the
  # primary attachment service above; RETENTION_ARCHIVE_STORAGE_SERVICE lets
  # an operator point them at a dedicated large disk or bucket instead. See
  # config/storage.yml's retention_archive_disk / retention_archive_s3.
  config.retention_archive_storage_service = RetentionArchiveStorageConfig.resolve(config)

  # Production traffic is terminated by the cluster ingress before reaching Rails.
  # Keep generated URLs, redirects, HSTS, and secure cookies aligned with that
  # proxy boundary unless an alternate deploy explicitly opts out.
  config.assume_ssl = env_boolean.call("SYRUS_ASSUME_SSL", "true")
  config.force_ssl = env_boolean.call("SYRUS_FORCE_SSL", "true")
  # Paths that in-cluster clients reach by pod IP, so with an IP Host header
  # and over plain HTTP: kubelet probes (/up, /readyz) and the Prometheus
  # scrape (/metrics), which Rails would otherwise answer with 403 "Blocked
  # host". /metrics keeps its own guard (MetricsController#authorize_scrape).
  in_cluster_path = ->(request) { request.path.in?(%w[/up /readyz /metrics]) }
  config.ssl_options = { redirect: { exclude: in_cluster_path } }

  # Enable DNS rebinding protection and other `Host` header attacks. Add extra
  # ingress names with SYRUS_ALLOWED_HOSTS as a comma-separated list.
  config.hosts.concat(allowed_hosts)
  config.host_authorization = { exclude: in_cluster_path }

  # Log to STDOUT with the current request id as a default log tag.
  # MCP sidecars use stdout as the JSON-RPC protocol stream, so any
  # Rails-side logging in those processes must go to stderr instead.
  config.log_tags = [ :request_id ]
  sidecar_process = ENV["SYRUS_MCP_SIDECAR"].present? || ENV["SYRUS_CHAT_MCP_SIDECAR"].present?
  log_device = sidecar_process ? STDERR : STDOUT
  config.logger = ActiveSupport::TaggedLogging.logger(log_device)

  if allowed_hosts_env_blank
    Rails.logger.warn(
      "[HostAuthorization] SYRUS_ALLOWED_HOSTS is set but blank; using SYRUS_APP_HOST for host authorization"
    )
  end

  # Change to "debug" to log everything (including potentially personally-identifiable information!).
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Prevent health checks from clogging up the logs.
  config.silence_healthcheck_path = "/up"

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  # Replace the default in-process memory cache store with a durable alternative.
  config.cache_store = :solid_cache_store

  # Replace the default in-process and non-durable queuing backend for Active Job.
  config.active_job.queue_adapter = :solid_queue
  config.solid_queue.connects_to = { database: { writing: :queue } }

  smtp_configured = ENV["SMTP_ADDRESS"].present?
  config.action_mailer.raise_delivery_errors = env_boolean.call(
    "SYRUS_MAILER_RAISE_DELIVERY_ERRORS",
    smtp_configured.to_s
  )
  config.action_mailer.default_url_options = { host: app_host, protocol: "https" }

  if smtp_configured
    config.action_mailer.delivery_method = :smtp
    config.action_mailer.smtp_settings = {
      address: ENV.fetch("SMTP_ADDRESS"),
      port: ENV.fetch("SMTP_PORT", 587).to_i,
      user_name: ENV["SMTP_USERNAME"],
      password: ENV["SMTP_PASSWORD"],
      authentication: ENV.fetch("SMTP_AUTHENTICATION", "plain").to_sym,
      enable_starttls_auto: env_boolean.call("SMTP_ENABLE_STARTTLS_AUTO", "true")
    }.compact
  end

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Do not dump schema after migrations.
  config.active_record.dump_schema_after_migration = false

  # Production uses MySQL. The checked-in db/schema.rb is produced by the
  # SQLite dev/test adapter, so fresh MySQL installs must migrate from zero
  # instead of loading that adapter-specific Ruby dump.
  #
  # Single-host "local mode" (SYRUS_SQLITE) runs production against SQLite —
  # there the SQLite-generated schema.rb is exactly right, so load it directly
  # (faster and more reliable than migrating from zero).
  config.active_record.schema_format = ENV["SYRUS_SQLITE"].present? ? :ruby : :sql

  # Allow 12-factor/Docker deploys to provide Active Record Encryption keys
  # through environment variables. If absent, Rails falls back to credentials.
  ActiveRecordEncryptionConfig.apply_env_overrides!(config)

  # Only use :id for inspections in production.
  config.active_record.attributes_for_inspect = [ :id ]
end
