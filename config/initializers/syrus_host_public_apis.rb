Rails.application.config.to_prepare do
  Syrus::Host::PublicApis.install!
  Syrus::PluginLoader.scan_external_plugins!
end

Rails.application.reloader.before_class_unload do
  Syrus::Host::PublicApis.remove_aliases!
end
