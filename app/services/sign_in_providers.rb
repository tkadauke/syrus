module SignInProviders
  class << self
    def available
      Syrus::PluginRegistry.providers_for(:sign_in_provider).select do |provider|
        invoke(provider, :available?, false) { provider.available? }
      end
    end

    def find(key)
      available.find { |provider| provider.provider_key == key.to_s }
    end

    def invoke(provider, operation, fallback, &block)
      result = Syrus::PluginInvocation.call(
        extension_point: :sign_in_provider, provider:, operation:, on_decline: fallback, &block
      )
      Syrus::PluginInvocation.value(result)
    end
  end
end
