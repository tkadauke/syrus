module Actions
  class Catalog
    PART = /\A[a-zA-Z][a-zA-Z0-9_-]{0,79}\z/
    MAX = 40

    def self.owner(id)
      Syrus::PluginRegistry.expire_plugin_records!
      matches = Syrus::PluginRegistry.providers_for(:action_provider).select do |provider|
        next unless provider.is_a?(Module) && provider.const_defined?(:KEY, false)

        key = provider.const_get(:KEY, false)
        plugin = Syrus::PluginRegistry.plugin_name_for(provider)
        next if plugin == "core" || !key.is_a?(String) || !PART.match?(key)

        id == "#{plugin || 'core'}.#{key}"
      end
      matches.first if matches.one?
    end

    def self.identity(row)
      return unless row.is_a?(Hash)

      target = row.with_indifferent_access.slice(:type, :id, :revision).symbolize_keys
      target if target.size == 3 && target.values.all? { |v| v.is_a?(String) && v.present? && v.bytesize <= 256 }
    end
  end
end
