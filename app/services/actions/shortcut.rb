module Actions
  module Shortcut
    DEFAULT = { "character" => ">", "enabled" => true }.freeze
    RESERVED = %w[g / ? n p].freeze

    def self.for(user)
      user.ui_preferences.fetch("action_shortcut", DEFAULT)
    end

    def self.plugin_keys
      Syrus::PluginRegistry.providers_for(:action_provider).flat_map do |provider|
        next [] unless provider.is_a?(Module) && provider.const_defined?(:RESERVED_SHORTCUTS, false)

        Array(provider.const_get(:RESERVED_SHORTCUTS, false)).grep(String).map(&:downcase)
      end.uniq
    end

    def self.valid?(value, current:)
      return false unless value.is_a?(Hash) && value.keys.sort == DEFAULT.keys.sort
      return false unless [ true, false ].include?(value["enabled"])

      key = value["character"]
      return false unless key.is_a?(String) && key.match?(/\A[\p{L}\p{N}\p{P}\p{S}]\z/) && !RESERVED.include?(key.downcase)
      return true if !value["enabled"] && current["character"] == key

      !plugin_keys.include?(key.downcase)
    end
  end
end
