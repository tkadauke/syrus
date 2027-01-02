module Actions
  module Shortcut
    DEFAULT = { "character" => ">", "enabled" => true }.freeze
    RESERVED = %w[g / ? n p].freeze

    def self.for(user)
      user.ui_preferences.fetch("action_shortcut", DEFAULT)
    end

    def self.valid?(value)
      return false unless value.is_a?(Hash) && value.keys.sort == DEFAULT.keys.sort
      return false unless [ true, false ].include?(value["enabled"])

      key = value["character"]
      key.is_a?(String) && key.match?(/\A[\p{L}\p{N}\p{P}\p{S}]\z/) && !RESERVED.include?(key.downcase)
    end
  end
end
