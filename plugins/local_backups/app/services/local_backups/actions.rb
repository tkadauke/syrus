module LocalBackups
  class Actions
    KEY = "backups"
    OPERATIONS = %w[validate pin unpin delete download].freeze

    def self.discover(context)
      return {} unless context.user.admin? && !Syrus::Host::Current.delegated_repository_ids && LocalBackups.enabled?

      StorageRoot.new
      rows = { "create" => true }
      current = context.current
      scope = Backup.where(state: "completed")
      if current&.dig(:type) == "backup"
        backup = scope.find_by(uuid: current[:id])
        return rows unless backup && revision(backup) == current[:revision]

        rows.merge!("validate" => true, "download" => true, (backup.pinned? ? "unpin" : "pin") => true)
        rows["delete"] = Retention.new.eligible?(backup) || I18n.t("local_backups.protected")
      elsif scope.exists?
        rows.merge!(OPERATIONS.index_with(true))
        rows["delete"] = Retention.new.eligible_backups.exists? || I18n.t("local_backups.protected")
        rows.delete("pin") unless scope.exists?(pinned: false)
        rows.delete("unpin") unless scope.exists?(pinned: true)
      end
      rows
    rescue StorageRoot::Invalid
      { "create" => I18n.t("local_backups.unconfigured") }
    end

    def self.lookup(key, query, context)
      return [] unless OPERATIONS.include?(key) && discover(context)[key] == true

      scope = key == "delete" ? Retention.new.eligible_backups : Backup.where(state: "completed")
      scope = scope.where("INSTR(uuid, ?) > 0", query.strip)
      scope = scope.where(pinned: key == "unpin") if %w[pin unpin].include?(key)
      scope.order(completed_at: :desc).limit(context.limit).filter_map do |backup|
        break [] if context.cancelled?

        { type: "backup", id: backup.uuid, revision: revision(backup), label: "#{backup.completed_at&.iso8601} · #{backup.uuid}" }
      end
    end

    def self.revision(backup) = backup.updated_at.utc.iso8601(6)
  end
end
