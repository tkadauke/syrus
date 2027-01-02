module ConnectedAccounts
  class AdminPages
    include Syrus::Host::AdminPage

    def self.admin_pages
      [ { id: "connected_accounts.settings", label: "Connected accounts", label_key: "connected_accounts:settings.title",
          path: "/admin/connected_accounts", paths: [ "/admin/connected_accounts" ], component: "connected_accounts/ConnectedAccountsAdmin",
          group_id: "system", order: 86, settings: method(:search_fields) } ]
    end

    def self.search_fields
      providers = ProviderRegistry.all.reject { |provider| provider.key == "fake" }
      return [] if providers.empty?

      fields = [ { id: "account-provider", label_key: "connected_accounts:settings.provider" } ]
      providers.each do |provider|
        keys = %w[client_id client_secret allow_as_owner]
        unless provider.configuration.fetch("managed", false)
          keys += %w[authorize_url token_url revoke_url identity_url validate_url scope_catalog read_only_scopes api_origins]
        end
        keys.each do |key|
          fields << { id: "account-#{provider.key}-#{key}", label_key: "connected_accounts:settings.#{key}", context: provider.display_name }
        end
        next unless provider.token_authorization?

        %w[label token].each do |key|
          fields << { id: "instance-#{provider.key}-#{key}", label_key: "connected_accounts:instance.#{key}", context: provider.display_name }
        end
      end
      fields << { id: "instance-provider", label_key: "connected_accounts:instance.title" } if providers.any?(&:token_authorization?)
      fields
    end
  end
end
