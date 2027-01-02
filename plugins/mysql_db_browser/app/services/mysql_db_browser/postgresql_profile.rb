module MysqlDbBrowser
  class PostgresqlProfile
    Engine = CredentialStore::DatabaseConnections::Postgresql
    Profiles = Syrus::Host::DatabaseProfiles
    Draft = Data.define(:host, :port, :username, :default_database, :default_schema, :search_path, :tls_mode)

    def initialize(context)
      @context = context
    end

    def save(id:, attributes:, password:, &scope)
      profile = Profiles.save_postgresql!(context: @context, id:, attributes:) do |draft|
        raise ArgumentError unless Engine.valid?(draft)

        credential = if id
          CredentialStore::Credential.lock.find(draft.credential_store_credential_id)
        else
          raise ArgumentError if password.blank?

          CredentialStore::Credential.new(name: "postgresql-#{SecureRandom.uuid}", created_by: @context.user,
            owner_user: @context.user, credential_type: Engine::TYPE, allowed_surfaces: %w[admin workflow chat],
            allowed_tools: [ Engine::ADMIN, *Engine::TOOLS ])
        end
        # A saved password must never be forwarded to a replacement server.
        if id
          previous = Profiles.find(id, context: @context)
          raise ArgumentError if password.blank? && [ previous.host, previous.port ] != [ draft.host, draft.port ]
        end
        credential.assign_attributes(scope.call(credential))
        credential.assign_attributes(payload: password, last_rotated_at: Time.current) if password.present?
        credential.update!(description: "PostgreSQL · #{draft.label}",
          target_constraints: credential.target_constraints.to_h.merge("allowed_hosts" => [ draft.host ]))
        credential.id
      end
      self.class.json(profile, CredentialMaterial.credential_for(profile))
    end

    def self.json(profile, credential)
      profile.to_h.except(:credential_store_credential_id).merge(updated_at: profile.updated_at.iso8601(6), allow_writes: false, has_password: true,
        credential_scope_type: credential&.scope_type, credential_scope_id: credential&.scope_id, legacy_credentials: false)
    end

    def test(id:, attributes:, password:)
      if id
        return Profiles.connections(context: @context, consumer: Engine::ADMIN)&.test(id, override_password: password.presence)
      end

      draft = Draft.new(**Draft.members.index_with { |key| attributes[key] }.merge(port: Integer(attributes[:port].to_s, 10), tls_mode: "verify_full"))
      raise ArgumentError unless password.present? && Engine.valid?(draft)

      Engine.with_client(draft, password) { |client, engine| engine.probe(client) }
      { success: true }
    rescue Profiles::Unavailable, ArgumentError, TypeError
      { success: false }
    end
  end
end
