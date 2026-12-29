module MysqlDbBrowser
  class CredentialMaterial
    CREDENTIAL_TYPE = ClientOptions::TYPE
    ADMIN_TOOL_NAME = ClientOptions::ADMIN
    ALLOWED_TOOLS = [ ADMIN_TOOL_NAME, *ClientOptions::TOOLS ].freeze

    class CredentialStoreUnavailable < StandardError; end

    class << self
      def store!(connection, password, user:, scope_type: nil, scope_id: nil)
        value = password.to_s
        raise ArgumentError, "password is blank" if value.blank?
        raise CredentialStoreUnavailable, "credential_store plugin must be enabled to store MySQL connection passwords" unless credential_store_enabled?

        credential = credential_for(connection) || CredentialStore::Credential.new(created_by: user, owner_user: user)
        credential.assign_attributes(metadata_attributes_for(
          connection, user: user, credential: credential, scope_type: scope_type, scope_id: scope_id
        ).merge(
          payload: value,
          last_rotated_at: Time.current,
          revoked_at: nil
        ))
        credential.save!

        connection.update!(credential_store_credential_id: credential.id, credentials: {})
        credential
      end

      def sync_metadata!(connection, user:, scope_type: nil, scope_id: nil)
        return nil if connection.credential_store_credential_id.blank?
        raise CredentialStoreUnavailable, "credential_store plugin must be enabled to update MySQL connection credential metadata" unless credential_store_enabled?

        credential = credential_for(connection)
        return nil unless credential

        credential.update!(metadata_attributes_for(
          connection, user: user, credential: credential, scope_type: scope_type, scope_id: scope_id
        ))
        credential
      end

      def credential_for(connection)
        return nil if connection.credential_store_credential_id.blank?

        CredentialStore::Credential.find_by(id: connection.credential_store_credential_id)
      end

      def credentials_by_id_for(connections)
        credential_ids = connections.filter_map(&:credential_store_credential_id).uniq
        return {} if credential_ids.empty?

        CredentialStore::Credential.where(id: credential_ids).index_by(&:id)
      end

      private

      def metadata_attributes_for(connection, user:, credential:, scope_type:, scope_id:)
        selected_scope_type = scope_type.presence || credential.scope_type.presence || "user"
        selected_scope_id = selected_scope_type == "instance" ? nil : (scope_id.presence || credential.scope_id.presence || user.id)

        {
          name: "mysql-db-browser-connection-#{connection.id}",
          description: "MySQL DB Browser connection: #{connection.label}",
          credential_type: CREDENTIAL_TYPE,
          scope_type: selected_scope_type,
          scope_id: selected_scope_id,
          created_by: credential.created_by || user,
          owner_user: credential.owner_user || user,
          safe_metadata: {
            "host" => connection.host,
            "port" => connection.port,
            "username" => connection.username
          },
          target_constraints: {
            "allowed_hosts" => [ connection.host ]
          },
          allowed_surfaces: credential.persisted? ? credential.allowed_surfaces : %w[admin workflow chat],
          allowed_tools: credential.persisted? ? credential.allowed_tools : ALLOWED_TOOLS
        }
      end

      def credential_store_enabled?
        defined?(CredentialStore) && CredentialStore.enabled?
      end
    end
  end
end
