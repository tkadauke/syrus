# The test environment is used exclusively to run your application's
# test suite. You never need to work with it otherwise. Remember that
# your test database is "scratch space" for the test suite and is wiped
# and recreated between test runs. Don't rely on the data there!

require_relative "../retention_archive_storage"

Rails.application.configure do
  config.active_record.dump_schema_after_migration = false if ENV["SKIP_SCHEMA_DUMP"] == "1"
  # Settings specified here will take precedence over those in config/application.rb.

  # The suite assumes a UTC deployment regardless of the host's TZ; only an
  # explicit SYRUS_TIME_ZONE overrides it.
  config.x.server_time_zone = Syrus::ServerTimeZone.resolve(ENV.to_h.except("TZ"))
  config.time_zone = config.x.server_time_zone.name

  # While tests run files are not watched, reloading is not necessary.
  config.enable_reloading = false

  # Keep the executor scoped to requests and jobs. An example-wide executor
  # caches reads across raw search-index writes and loses its context stack
  # when concurrency specs switch between thread and fiber isolation.
  config.active_support.executor_around_test_case = false

  # Log at info, as production does. At debug every SQL statement -- hundreds
  # per example -- is formatted, colored and written to log/test.log, which no
  # spec reads. RAILS_LOG_LEVEL=debug brings the statements back for a run.
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Eager loading loads your entire application. When running a single test locally,
  # this is usually not necessary, and can slow down your test suite. However, it's
  # recommended that you enable it in continuous integration systems to ensure eager
  # loading is working properly before deploying your code.
  config.eager_load = ENV["CI"].present?

  # Configure public file server for tests with cache-control for performance.
  config.public_file_server.headers = { "cache-control" => "public, max-age=3600" }

  # Show full error reports.
  config.consider_all_requests_local = true
  config.cache_store = :null_store

  # Render exception templates for rescuable exceptions and raise for other exceptions.
  config.action_dispatch.show_exceptions = :rescuable

  # Disable request forgery protection in test environment.
  config.action_controller.allow_forgery_protection = false

  # Store uploaded files on the local file system in a temporary directory.
  config.active_storage.service = :test

  # See config/environments/production.rb for RETENTION_ARCHIVE_STORAGE_SERVICE.
  config.retention_archive_storage_service = RetentionArchiveStorageConfig.resolve(config)

  # Tell Action Mailer not to deliver emails to the real world.
  # The :test delivery method accumulates sent emails in the
  # ActionMailer::Base.deliveries array.
  config.action_mailer.delivery_method = :test

  # Set host to be used by links generated in mailer templates.
  config.action_mailer.default_url_options = { host: "example.com" }

  # Print deprecation notices to the stderr.
  config.active_support.deprecation = :stderr

  # Raises error for missing translations.
  # config.i18n.raise_on_missing_translations = true

  # Annotate rendered view with file names.
  # config.action_view.annotate_rendered_view_with_filenames = true

  # Raise error when a before_action's only/except options reference missing actions.
  config.action_controller.raise_on_missing_callback_actions = true

  # Test-only Active Record encryption keys. Fixed values so CI (which has no
  # master.key) can still round-trip `encrypts :attr` columns. Not real secrets.
  config.active_record.encryption.primary_key = "test_primary_key_at_least_32_bytes_xx"
  config.active_record.encryption.deterministic_key = "test_deterministic_key_at_least_32by"
  config.active_record.encryption.key_derivation_salt = "test_key_derivation_salt_min_32_byte"
end
