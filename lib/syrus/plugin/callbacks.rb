module Syrus
  module Plugin
    # Marker module for plugins that participate in the lifecycle callback system.
    #
    # Include this module in a provider class and override any methods needed.
    # All methods return nil by default so plugins only implement what they care about.
    # Methods are available as both instance and class methods via the included hook.
    module Callbacks
      def self.included(base)
        base.extend(self)
      end

      def on_boot = nil
      def on_shutdown = nil
      def on_enable = nil
      def on_disable = nil
      # Only local transactional writes. A failure rolls back the toggle.
      def on_disable_in_transaction = nil
      def on_tick = nil

      # Called on the /metrics scrape path (MetricsController), for a plugin
      # that samples a global, cache-mediated metric on its own tick (see
      # Metrics::QueueSampler's doc for why: the tick runs on a worker
      # process, /metrics is served by web, and the two do not share a
      # Syrus::Metrics registry). A plugin with nothing to refresh here
      # -- one whose metrics are incremented in-process at the event site --
      # simply leaves this at its default no-op.
      def on_metrics_scrape = nil

      # Registers a cleanup block for this plugin at the point an effect
      # takes hold (e.g. right after a daemon process is spawned), instead
      # of reconstructing the inverse later in a hand-written teardown
      # method. Runs in reverse registration order when the plugin's
      # effects are drained (see Syrus::Plugin::EffectRegistry).
      def effect(&cleanup)
        Syrus::Plugin::EffectRegistry.register(effect_plugin_name, &cleanup)
      end

      private

      def effect_plugin_name
        name = Syrus::PluginRegistry.plugin_name_for(self)
        unless name
          raise "Unable to resolve plugin name for #{self} — is it declared through " \
                "`lifecycle callback_providers: #{self}` in the plugin manifest?"
        end

        name
      end
    end
  end
end
