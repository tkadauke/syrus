module ConnectedAccounts
  class AccountActions
    KEY = "accounts"

    def self.discover(context)
      return {} unless context.user.admin? && !context.cancelled?

      providers = ProviderRegistry.all
      rows = {}
      rows["edit_provider"] = true if providers.any? { |item| item.key != "fake" }
      tokens = providers.select(&:token_authorization?).map(&:key)
      if tokens.any?
        connected = removable(tokens).distinct.pluck(:provider)
        rows["add_account"] = true if (tokens - connected).any?
        rows["remove_account"] = true if connected.any?
      end
      rows
    end

    def self.lookup(key, query, context)
      return [] unless context.user.admin? && key == "remove_account" && !context.cancelled?

      scope = removable(ProviderRegistry.all.select(&:token_authorization?).map(&:key))
      text = query.strip
      if text.match?(/\A\d+\z/)
        scope = scope.where(id: text)
      elsif text.present?
        scope = scope.where(Account.arel_table[:display_label].matches("%#{Account.sanitize_sql_like(text, "!")}%", "!"))
      end
      scope.order(:id).limit(context.limit).map do |account|
        { type: "instance_account", id: account.id.to_s, revision: account.updated_at.iso8601(6),
          label: "#{account.provider} · #{account.display_label}".truncate(250) }
      end
    end

    def self.removable(tokens)
      Account.where(owner_kind: "instance", provider: tokens).where.not(status: "revoked")
    end
  end
end
