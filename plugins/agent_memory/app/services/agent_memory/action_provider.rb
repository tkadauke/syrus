module AgentMemory
  class ActionProvider
    KEY = "memories"
    RECORDS = %w[edit delete publish unpublish].freeze

    def self.selected?(user)
      Syrus::Host::Memory.selected_provider(user:) == "agent_memory"
    end

    def self.discover(context)
      return {} unless selected?(context.user)

      rows = { "new" => true, "search" => true }
      rows["preview"] = true if Syrus::Host::Memory.capability_available?(:backup_import)
      rows["backup"] = true if Syrus::Host::Memory.capability_available?(:backup_export)
      target = context.current
      RECORDS.each do |key|
        scope = records(context.user, key)
        if target&.dig(:type) == "memory"
          record = scope.find_by(id: target[:id])
          rows[key] = true if record && identity(record) == target
        elsif scope.exists?
          rows[key] = true
        end
      end
      rows
    end

    def self.records(user, key)
      scope = Entry.active
      scope = scope.for_user(user) unless user.admin?
      return scope.where(scope: Entry::TOOL_SCOPES) if key == "edit"
      return scope.published if key == "unpublish"
      return scope unless key == "publish"

      scope.where(scope: "repository", published: false).joins(:repository)
        .where("repositories.user_id = agent_memory_entries.user_id")
    end

    def self.identity(record)
      { type: "memory", id: record.id.to_s, revision: record.updated_at.iso8601(6) }
    end

    def self.lookup(key, query, context)
      return [] unless RECORDS.include?(key)

      records(context.user, key).where("agent_memory_entries.content LIKE ?", "%#{Entry.sanitize_sql_like(query)}%")
        .order(id: :desc).limit(context.limit).map do |record|
          identity(record).merge(label: "##{record.id} · #{record.content.squish.truncate(180)}")
        end
    end
  end
end
