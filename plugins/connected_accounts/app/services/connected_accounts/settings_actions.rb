module ConnectedAccounts
  class SettingsActions
    KEY = "connections"

    def self.discover(context) = new(context.user).discover(context.current)
    def self.lookup(key, query, context) = new(context.user).lookup(key, query, context.limit)
    def self.revision(account) = account.updated_at.utc.iso8601(6)

    def initialize(user)
      @accounts = Account.where(owner_kind: "user", owner_user: user).where.not(status: "revoked")
      @providers = ProviderRegistry.all.select do |provider|
        next false if provider.token_authorization?

        provider.connect_scope_keys
        true
      rescue ActiveRecord::RecordNotFound
        false
      end
    end

    def discover(current)
      commands = {}
      commands["connect"] = true if @providers.any?(&:oauth_authorization?)
      commands["createPersonal"] = true if @providers.any?(&:personal_token_authorization?)
      commands["memory"] = true if Syrus::Host::Memory.providers.any?
      %w[edit disconnect rotatePersonal].each do |key|
        if current && current[:type] == "connection"
          record = scope(key).find_by(id: current[:id])
          commands[key] = true if record && self.class.revision(record) == current[:revision]
        else
          commands[key] = true if scope(key).exists?
        end
      end
      commands
    end

    def scope(key)
      providers = @providers
      providers = providers.select(&:personal_token_authorization?) if key == "rotatePersonal"
      providers = providers.select(&:supports_read_only) if key == "edit"
      @accounts.where(provider: providers.map(&:key))
    end

    def lookup(key, query, limit)
      choices = {
        "connect" => -> { @providers.select(&:oauth_authorization?).map { |p| [ p.key, p.display_name ] } },
        "createPersonal" => -> { @providers.select(&:personal_token_authorization?).map { |p| [ p.key, p.display_name ] } },
        "memory" => -> { Syrus::Host::Memory.providers.map { |p| [ p.fetch(:key), p.fetch(:display_name) ] } }
      }[key]
      if choices
        return choices.call.filter_map do |id, label|
          next unless query == "@#{id}" || label.downcase.include?(query.downcase)
          { type: key, id: id.to_s, revision: "1", label: }
        end
      end

      relation = scope(key)
      relation = if query.match?(/\A@\d+\z/)
        relation.where(id: query.delete_prefix("@"))
      else
        relation.where("LOWER(display_label) LIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%")
      end
      relation.order(:id).limit(limit).map do |row|
        { type: "connection", id: row.id.to_s, revision: self.class.revision(row), label: "#{row.display_label.first(225)} ##{row.id}" }
      end
    end
  end
end
