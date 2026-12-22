module Achievements
  # Runs the one-time silent historical reconciliation for the current catalog
  # version. Enqueued when the plugin is enabled and at boot for installations
  # that already had it enabled; the marker makes every extra enqueue a no-op.
  class ReconciliationJob < PluginJob
    plugin :achievements

    def perform
      Achievements::Historical::Reconciler.call
    end

    # Cheap guard for callers that would otherwise enqueue on every boot.
    def self.enqueue_if_needed
      return unless Achievements.enabled?
      return if Achievements::Reconciliation.completed?(Achievements::Catalog::RECONCILIATION_VERSION)

      perform_later
    end
  end
end
