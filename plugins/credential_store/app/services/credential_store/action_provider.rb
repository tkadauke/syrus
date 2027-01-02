module CredentialStore
  class ActionProvider
    KEY = "vault"

    def self.discover(context)
      return {} unless CredentialStore.enabled? && context.user

      scope = ManagementAuthorization.new(context.user).visible_scope
      commands = %w[create probe inspect confirm].index_with(true)
      commands["edit"] = true if scope.exists?
      commands.merge!("rotate" => true, "revoke" => true) if scope.where(revoked_at: nil).exists?
      commands
    end

    def self.lookup(key, query, context)
      return [] unless CredentialStore.enabled? && context.user && %w[edit rotate revoke].include?(key)

      authorization = ManagementAuthorization.new(context.user)
      scope = authorization.visible_scope
      scope = scope.where(revoked_at: nil) unless key == "edit"
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%"
      scope.where("LOWER(name) LIKE ?", pattern).order(:name, :id).limit(context.limit)
        .select(:id, :name, :scope_type, :scope_id, :updated_at).filter_map do |credential|
          next if context.cancelled? || !authorization.can_manage?(credential)

          { type: "credential", id: credential.id.to_s, revision: credential.updated_at.iso8601(6),
            label: "#{credential.name.truncate(200)} · #{credential.scope_type} ##{credential.id}" }
        end
    end
  end
end
