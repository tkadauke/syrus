# Process-wide caches keep their production TTLs in the test environment (a
# zero TTL made every read go back to the database and hid the staleness other
# processes see in production). A commit clears the writing process's copy,
# but an example's writes are rolled back, which runs no commit callback: clear
# each cache before every example so one example's rolled-back rows can never
# answer the next one's reads. The plugin record cache is cleared by
# spec/support/bundled_plugins.rb, which restores plugin records first.
RSpec.configure do |config|
  config.before do
    Feature.clear_enabled_cache!
    OperationalLogging.reset_instance_configuration_cache!
  end
end
