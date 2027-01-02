module ConnectedAccounts
  class SidebarPages
    include Syrus::Host::SidebarPage

    def self.search_fields
      fields = { "connect" => "connected_accounts:accounts.connect" }
      fields["memory-store"] = "connected_accounts:memory.title" if Syrus::Host::Memory.providers.any?
      personal_tokens = ProviderRegistry.all.select(&:personal_token_authorization?).map(&:key)
      if personal_tokens.any?
        fields["personal-label"] = "connected_accounts:accounts.personal_token.label"
        fields["personal-token"] = "connected_accounts:accounts.personal_token.token"
      end
      user = Syrus::Host::Current.user
      if user
        providers = Account.where(owner_kind: "user", owner_user: user).distinct.pluck(:provider)
        fields["read-only"] = "connected_accounts:accounts.read_only" if providers.any?
        if providers.intersect?(personal_tokens)
          fields["rotate-token"] = "connected_accounts:accounts.personal_token.rotate"
        end
      end
      fields
    end

    def self.sidebar_pages
      [
        {
          id: "connected_accounts.accounts",
          label: "Connected accounts",
          label_key: "connected_accounts:nav_accounts",
          path: "/settings/connected_accounts",
          paths: [ "/settings/connected_accounts" ],
          component: "connected_accounts/ConnectedAccountsSettings",
          section: "settings",
          settings: method(:search_fields),
          order: 75
        }
      ]
    end
  end
end
