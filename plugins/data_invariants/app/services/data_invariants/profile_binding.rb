module DataInvariants
  class ProfileBinding
    SHARED_POSTGRESQL = CredentialStore::DatabaseConnections::Postgresql::TYPE
    Profiles = Syrus::Host::DatabaseProfiles
    Endpoint = Data.define(:host, :port, :default_database, :username) do
      def fingerprint = Digest::SHA256.hexdigest(JSON.generate(to_h.values))
      def matches?(profile) = to_h == profile.to_h.slice(*members)
    end

    def self.resolve(context, id, lock: false)
      Profiles.connections(context:, consumer: "data_invariants")&.invariant_profile(id, lock:)
    end

    def self.public_schema?(profile)
      profile.engine == "postgresql" && profile.tls_mode == "verify_full" && !profile.allow_writes &&
        CredentialStore::DatabaseConnections::Postgresql.schemas(profile) == [ "public" ]
    end

    def self.with_password(context, profile)
      id = profile.credential_store_credential_id
      unless CredentialStore::Credential.where(id: id).pick(:credential_type) == SHARED_POSTGRESQL
        return with_login(context, id) do |endpoint, password, revision|
          raise Database::Unavailable unless endpoint.matches?(profile)

          yield password, revision
        end
      end

      revision = nil
      validate = lambda do |credential|
        revision = credential.updated_at
        CredentialStore::DatabaseConnections.grant_denial(credential, "data_invariants", profile.host)
      end
      CredentialStore::Broker.with_credential_payload(context:, credential: id, type: SHARED_POSTGRESQL,
        credential_validator: validate, purpose: "Read Data Invariants target", tool_name: "data_invariants",
        target: { host: profile.host }) do |password, _|
        yield password, revision
      end
    end

    # Only the legacy credential broker can read this login. Never return
    # its payload to migration callers or store it on a saved profile.
    def self.with_login(context, id)
      stored = CredentialStore::Credential.where(id: id).pick(:safe_metadata)
      host = stored["host"] if Hash === stored
      raise Database::Unavailable unless String === host && /\A[a-zA-Z0-9.:-]+\z/.match?(host)

      revision = nil
      capture = lambda do |credential|
        revision = credential.updated_at
        nil
      end
      CredentialStore::Broker.with_credential_payload(context:, credential: id,
        credential_validator: capture, type: "data_invariants.postgresql", purpose: "Read Data Invariants target",
        tool_name: "data_invariants", target: { host: host }) do |payload, metadata|
        settings = metadata.fetch(:safe_metadata)
        raise Database::Unavailable unless settings.fetch("host") == host

        login = JSON.parse(payload, allow_duplicate_key: false)
        raise Database::Unavailable unless Hash === login && %w[database username password].all? do |key|
          String === login[key] && login[key].present? && !login[key].include?("\0")
        end
        database = login.fetch("database")
        raise Database::Unavailable unless /\A[a-zA-Z0-9_-]+\z/.match?(database)
        port = Integer(settings.fetch("port", 5432))
        raise Database::Unavailable unless port.between?(1, 65_535)

        yield Endpoint.new(host, port, database, login.fetch("username")), login.fetch("password"), revision
      end
    end
  end
end
