module CredentialStore
  class AdminPages
    include Syrus::Host::AdminPage

    def self.admin_pages
      [
        {
          id: "credential_store.credentials",
          label: "Credential Store",
          label_key: "credential_store:nav_credentials",
          path: "/admin/credential_store",
          paths: [ "/admin/credential_store" ],
          component: "credential_store/CredentialStoreAdmin",
          group_id: "system",
          settings: method(:search_fields),
          order: 85
        }
      ]
    end

    COMMON = %w[name credential_type scope_type scope_target description_label allowed_surfaces expires_at].freeze
    GENERIC = %w[payload safe_metadata target_constraints].freeze
    SSH = %w[ssh_private_key ssh_passphrase_optional ssh_host ssh_username ssh_port ssh_allowed_hosts ssh_manual_line].freeze

    def self.search_fields
      user = Syrus::Host::Current.user
      return [] unless user&.admin?

      fields = descriptors("new", COMMON + GENERIC + %w[allowed_credential_wrappers])
      fields.concat(descriptors("new", SSH)) if Syrus::Host::PluginRegistry.credential_types.any? { |entry| entry["name"] == "ssh_private_key" }
      authorization = ManagementAuthorization.new(user)
      authorization.visible_scope.select(:id, :credential_type, :scope_type, :scope_id).each do |record|
        next unless authorization.can_manage?(record)
        keys = COMMON + (record.credential_type == "ssh_private_key" ? SSH : GENERIC)
        if DatabaseConnections::InvariantAccess.supported?(record.credential_type)
          keys << "invariant_access"
        elsif !ConsumerRegistry.plugin_managed_type?(record.credential_type)
          keys << "allowed_credential_wrappers"
        end
        fields.concat(descriptors(record.id, keys))
      end
      fields
    end

    def self.descriptors(id, keys)
      context = id == "new" ? { context_key: "credential_store:new_credential" } : { context: "##{id}" }
      keys.map { |key| { id: "credential-#{id}-#{key}", label_key: "credential_store:#{key}", **context } }
    end
  end
end
