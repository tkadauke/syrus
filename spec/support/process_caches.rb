# Process-wide caches keep their production TTLs in the test environment (a
# zero TTL made every read go back to the database and hid the staleness other
# processes see in production). A commit clears the writing process's copy,
# but an example's writes are rolled back, which runs no commit callback: clear
# each cache before every example so one example's rolled-back rows can never
# answer the next one's reads. Rolled-back rows also hand their ids to the next
# example's records, and a frozen clock their timestamps, so a cache keyed on
# both would answer for a different record. The plugin record cache is cleared
# by spec/support/bundled_plugins.rb, which restores plugin records first.
require_relative "spec_world"

SpecWorld.part(:process_caches) do
  Feature.clear_enabled_cache!
  OperationalLogging.reset_instance_configuration_cache!
  RuntimeSessions::LivenessReconciler.clear_live_cache!
end
