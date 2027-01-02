module CredentialStore
  class DatabaseConnections
    # Background checks require two grants. Preserve the initiating user's
    # scope and surface, then lease only under the scheduled API grant.
    class InvariantAccess
      Snapshot = Data.define(:profile, :type, :revision)
      LEGACY = "data_invariants.postgresql".freeze

      GRANTS = {
        "off" => [],
        "preview" => [ "data_invariants" ],
        "checks" => [ "data_invariants", SCHEDULED ]
      }.freeze

      def self.supported?(type) = [ Mysql::TYPE, Postgresql::TYPE, LEGACY ].include?(type)

      def self.mode_for(credential)
        return unless supported?(credential.credential_type)

        GRANTS.keys.reverse.find { |mode| (GRANTS.fetch(mode) - Array(credential.allowed_tools)).empty? }
      end

      # Only the two read grants are editable. Never replace browser permissions
      # or accept caller-supplied tool names for a managed credential.
      def self.tools_for(credential, mode)
        return unless GRANTS.key?(mode) && mode_for(credential)

        (Array(credential.allowed_tools) - GRANTS.fetch("checks")) + GRANTS.fetch(mode)
      end

      def initialize(context, profiles, id, background)
        @context, @profiles, @id, @background = context, profiles, id, background
        @api = Syrus::Host::ToolContext.new(surface: :api, role: nil, user: context.user,
          chat_session: context.chat_session, repository: context.repository) if background
      end

      def resolve(lock: false)
        return unless CredentialStore.enabled? && Integer === @id && @id.positive?

        Credential.uncached do
          profile = @profiles.call(@id, lock:).first
          next unless eligible?(profile)

          credential = Credential.lock(lock).find_by(id: profile.credential_store_credential_id)
          snapshot = authorized_snapshot(profile, credential, {})
          next unless snapshot
          next if @background && !broker(snapshot, true).permits?(credential)

          snapshot
        end
      end

      def choices
        return [] unless CredentialStore.enabled?

        profiles = @profiles.call(nil).select { |profile| eligible?(profile) }
        credentials = Credential.where(id: profiles.filter_map(&:credential_store_credential_id)).index_by(&:id)
        visibility = {}
        profiles.select { |profile| authorized_snapshot(profile, credentials[profile.credential_store_credential_id], visibility) }
      end

      def resolve_for_use!(target_id:, operation:)
        snapshot = resolve
        return snapshot if snapshot

        actor = @api || @context
        CredentialAccessEvent.record!(credential: nil, user: actor.user, chat_session: actor.chat_session,
          repository: actor.repository, surface: actor.surface.to_s, action: "use", result: "denied",
          tool_name: @background ? SCHEDULED : "data_invariants", purpose: "Read Data Invariants target",
          denial_reason: "database connection unavailable", metadata: { profile_id: @id, target_id:, operation: })
        raise Unavailable
      end

      def with_session(snapshot, timeout_ms:, target_id:, operation:)
        raise Unavailable unless @background == (operation == :scan)
        raise Unavailable unless snapshot && resolve == snapshot && Integer === timeout_ms && timeout_ms.between?(1, 60_000)

        deadline = Time.current + Broker::DEFAULT_LEASE_TTL
        check = -> { Time.current < deadline && resolve == snapshot }
        broker(snapshot, @background, target_id:, operation:).with_payload do |payload, metadata|
          raise Unavailable unless check.call

          password = snapshot.type == LEGACY ? legacy_password(snapshot.profile, payload, metadata) : payload
          engine = ENGINES.fetch(snapshot.profile.engine)
          engine.with_invariant_session(snapshot.profile, password, timeout_ms, check) do |session|
            yield session
            raise Unavailable unless check.call
            nil
          ensure
            session.release
          end
        end
      rescue Broker::Error
        raise Unavailable, "Database connection unavailable", cause: nil
      end

      private

      def eligible?(profile)
        profile && profile.default_database.present? && ENGINES[profile.engine]&.valid?(profile) && allowed_surface?(profile) &&
          (profile.engine != "postgresql" || (!profile.allow_writes && Postgresql.schemas(profile) == [ "public" ]))
      end

      def authorized_snapshot(profile, credential, visibility)
        return unless credential
        type = credential.credential_type
        return unless type == ENGINES.fetch(profile.engine)::TYPE || (profile.engine == "postgresql" && type == LEGACY)

        snapshot = Snapshot.new(profile, type, credential.updated_at)
        snapshot if broker(snapshot, false).permits?(credential, visibility:)
      end

      def allowed_surface?(profile)
        return profile.agentic_access_enabled && AGENT_ROLES.fetch(:chat).include?(@context.role) if @context.chat?

        @context.role.nil? && (@context.surface == :api || (@context.surface == :admin && @context.user.admin?))
      end

      def broker(snapshot, scheduled, **audit)
        profile = snapshot.profile
        tool = scheduled ? SCHEDULED : "data_invariants"
        Broker.new(context: scheduled ? @api : @context, credential_ref: profile.credential_store_credential_id,
          type: snapshot.type, purpose: "Read Data Invariants target", tool_name: tool, target: { host: profile.host },
          expires_in: Broker::DEFAULT_LEASE_TTL,
          attempt_metadata: audit.merge(profile_id: profile.id, engine: profile.engine, initiating_surface: @context.surface),
          credential_validator: ->(credential) { DatabaseConnections.grant_denial(credential, tool, profile.host) })
      end

      def legacy_password(profile, payload, metadata)
        settings = metadata.fetch(:safe_metadata)
        login = JSON.parse(payload, allow_duplicate_key: false)
        raise Unavailable unless settings["host"] == profile.host && Integer(settings.fetch("port", 5432)) == profile.port &&
          Hash === login && login["database"] == profile.default_database && login["username"] == profile.username &&
          String === login["password"] && login["password"].present? && !login["password"].include?("\0")

        login["password"]
      end
    end
  end
end
