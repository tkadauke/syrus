module MysqlDbBrowser
  class ActionProvider
    KEY = "connections"

    def self.discover(context)
      return {} unless context.user.admin? && MysqlDbBrowser.enabled? && CredentialStore.enabled?

      available = Syrus::Host::MysqlConnection.exists? || postgres(context).any?
      status = available || I18n.t("mysql_db_browser.no_connections")
      %w[edit remove test choose_database choose_table build execute].index_with { status }.merge("create" => true)
    end

    def self.lookup(key, query, context)
      return [] if context.cancelled? || discover(context)[key] != true || key == "create"

      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%"
      mysql = Syrus::Host::MysqlConnection.where("LOWER(label) LIKE ?", pattern).order(:label, :id)
        .limit(context.limit).pluck(:id, :label, :updated_at)
      rows = mysql.map { |id, label, time| choice(id, label, time, "mysql") }
      unless context.cancelled?
        postgres(context).each do |profile|
          next unless profile.label.downcase.include?(query.downcase)

          rows << choice(profile.id, profile.label, profile.updated_at, "postgresql")
        end
      end
      rows.sort_by { |row| row[:label] }.first(context.limit)
    end

    def self.choice(id, label, time, engine)
      { type: engine, id: id.to_s, revision: time.iso8601(6),
        label: "#{label.truncate(200)} · #{engine} ##{id}" }
    end

    def self.postgres(context)
      actor = Syrus::Host::ToolContext.new(surface: Syrus::Host::MysqlConnection::ADMIN_SURFACE,
        role: nil, user: context.user, allowed_repository_ids: Syrus::Host::RepositoryRecord.ids)
      profiles = Syrus::Host::DatabaseProfiles
      allowed = Array(profiles.connections(context: actor, consumer: "postgresql.admin")&.list).map(&:id).to_set
      profiles.list(context: actor, engine: "postgresql").select { |profile| allowed.include?(profile.id) }
    end
  end
end
