module PendingActions
  REGISTRY = {}

  def self.for(action_key)
    key = action_key.to_s

    return REGISTRY[key] if REGISTRY.key?(key)

    load_action_class(key)

    REGISTRY.fetch(key) { raise UnknownAction, "unknown pending action: #{action_key}" }
  end

  def self.registered?(action_key)
    self.for(action_key)
    true
  rescue UnknownAction
    false
  end

  # The plugin whose directory defines the action's class, or nil for a core
  # (or anonymous) action. A plugin tool's approval_effect claim is honoured
  # only for a card its own plugin registers (AuthorizationSupport).
  def self.owning_plugin(action_key)
    klass = self.for(action_key)
    return nil if klass.name.blank?

    path = Object.const_source_location(klass.name)&.first
    return nil if path.blank?

    path = File.expand_path(path)
    Syrus::PluginRegistry.all_plugins.find do |manifest|
      root = manifest.plugin_root.to_s
      root.present? && path.start_with?("#{File.expand_path(root)}#{File::SEPARATOR}")
    end&.name&.to_s
  rescue UnknownAction
    nil
  end

  def self.register(klass)
    REGISTRY[klass.action_key] = klass
  end

  UnknownAction = Class.new(StandardError)

  def self.load_action_class(action_key)
    "PendingActions::#{action_key.to_s.camelize}".safe_constantize
  end
end
