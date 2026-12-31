Rails.application.config.after_initialize do
  Syrus::PluginRegistry.register_direct(:navigation_provider, Navigation::Records)
end
