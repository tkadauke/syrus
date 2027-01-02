require "timeout"

module CredentialStore
  # Construct through Syrus::Host::DatabaseProfiles.connections. Never retain
  # resolved profiles, credentials or sockets between operations.
  class DatabaseConnections
    class Unavailable < Syrus::Host::DatabaseProfiles::Unavailable; end
    class Disabled < Unavailable; end

    # No driver or secret is accessible through the session API. Drop both
    # references on block exit, even if a caller keeps the session object.
    class Session
      def initialize(client, check)
        @client = client
        @check = check
      end

      def release
        @client = @check = nil
      end

      def inspect = "#<#{self.class.name}>"
      def as_json(*) = {}

      private

      def authorize!
        @check&.call || raise(Unavailable, "Database connection unavailable")
      end
    end

    Summary = Data.define(:id, :label, :engine, :default_database, :default_schema, :search_path,
      :agentic_access_enabled, :allow_writes, :created_at, :updated_at)
    SCHEDULED = "database.scheduled_read".freeze
    ENGINES = { "mysql" => Mysql, "postgresql" => Postgresql }.freeze
    TIMEOUT = 5
    AGENT_ROLES = {
      chat: [ Syrus::Host::AgentRole::CHAT_PLANNER, Syrus::Host::AgentRole::COWORKER_CHAT ].freeze,
      run: [ Syrus::Host::AgentRole::WORKFLOW_IMPLEMENT, Syrus::Host::AgentRole::COWORKER ].freeze
    }.freeze

    def self.grant_denial(credential, consumer, host)
      return "database consumer not granted" unless credential.allowed_tools.include?(consumer)
      "database host not granted" unless Array(credential.target_constraints["allowed_hosts"]).include?(host)
    end

    def initialize(request)
      @context = request.caller_context
      @consumer = request.consumer
      @profiles = request.profiles
    end

    def list
      authorized(nil).map { |profile| summary(profile) }
    end

    def find(id)
      profile = resolve(id)
      summary(profile) if profile
    end

    def invariant_access(id, background: false)
      raise Unavailable unless consumer == "data_invariants" && context&.user && !restricted?

      InvariantAccess.new(context, @profiles, id, background)
    end

    # Discovery uses the same read grant as execution, even when the
    # caller can administer or browse other connections.
    def invariant_choices
      return [] unless consumer == "data_invariants" && context&.user && !restricted?

      InvariantAccess.new(context, @profiles, nil, false).choices.map do |profile|
        profile.to_h.slice(:id, :label, :engine, :default_database, :default_schema)
      end
    end

    # Binding and migration can inspect existing browser grants without
    # granting permission to execute an invariant.
    def invariant_profile(id, lock: false)
      invariant_profiles([ id ], lock:).first
    end

    def invariant_profiles(ids, lock: false)
      return [] unless consumer == "data_invariants" && CredentialStore.enabled? && context&.user && !restricted?
      return [] unless ids.is_a?(Array) && ids.all? { |id| id.is_a?(Integer) && id.positive? }
      interactive = context.role.nil? && (context.surface == :api || (context.surface == :admin && context.user.admin?))
      return [] unless interactive || (context.chat? && AGENT_ROLES.fetch(:chat).include?(context.role))

      profiles = @profiles.call(ids, lock:)
      credentials = Credential.where(id: profiles.filter_map(&:credential_store_credential_id)).index_by(&:id)
      visibility = {}
      profiles.select do |profile|
        credential = credentials[profile.credential_store_credential_id]
        next unless credential && profile.default_database.present? && ENGINES[profile.engine]&.valid?(profile)
        next if context.chat? && !profile.agentic_access_enabled

        invariant_broker(profile, credential).permits?(credential, visibility:) ||
          broker(profile).permits?(credential, visibility:)
      end
    end

    # Preserve the browser's setup hint only after all scope checks pass.
    def find_for_agent!(id)
      return unless id.to_s.match?(/\A[1-9]\d*\z/) && context && (context.chat? || context.run?)

      profile = authorized(id.to_s.to_i, check_enabled: false).first
      return unless profile
      raise Disabled unless profile.agentic_access_enabled

      summary(profile)
    end

    def test(id, override_password: nil)
      if override_password
        profile = resolve(id)
        raise Unavailable, "Database connection unavailable" unless profile && context.surface == :admin

        engine = ENGINES.fetch(profile.engine)
        engine.with_client(profile, override_password) { |client| engine.probe(client) }
      else
        open_session(id) { |client, engine| engine.probe(client) }
      end
      { success: true }
    rescue Unavailable => e
      { success: false, error: e.message }
    end

    def with_session(id)
      if Mysql::TOOLS.include?(consumer) && consumer != Mysql::QUERY
        raise Unavailable, "Database connection unavailable"
      end

      open_session(id) do |client, engine, _, _, check|
        engine.read_only(client)
        reader = Reader.new(client, check, engine)
        yield reader
      ensure
        reader&.release
      end
    end

    def with_postgresql_browser(id, expected_updated_at: nil)
      raise Unavailable unless [ Postgresql::ADMIN, "postgresql.read" ].include?(consumer)

      with_lease(id, expected_updated_at:) do |profile, engine, password, check|
        raise Unavailable unless engine == Postgresql

        engine.load_driver
        session = Postgresql::BrowserSession.new(profile, check, password)
        yield session
      ensure
        session&.release
      end
    end

    # Browser SQL classification and streaming live in its executor. Recheck
    # the current write flag before allowing a non-transactional query.
    def with_mysql_client(id, expected_updated_at: nil, &block)
      raise Unavailable unless [ Mysql::ADMIN, Mysql::QUERY ].include?(consumer)

      browser_session(id, expected_updated_at:, &block)
    end

    def with_mysql_metadata(id, expected_updated_at: nil)
      raise Unavailable unless consumer == Mysql::ADMIN || Mysql::MetadataSession::OPERATIONS.key?(consumer)

      browser_session(id, expected_updated_at:) { |session| yield Mysql::MetadataSession.new(session, consumer) }
    end

    def browser_session(id, expected_updated_at:)
      open_session(id, mysql_only: true, expected_updated_at:) do |client, _, profile, password, check|
        session = Mysql::BrowserSession.new(client, password, check, writable?(profile))
        yield session
      ensure
        session&.release
      end
    end

    private :browser_session

    class Reader < Session
      MAX_ROWS = 500
      MAX_BYTES = 1_000_000

      def initialize(client, check, engine)
        super(client, check)
        @engine = engine
      end

      def query(sql)
        raise Unavailable unless sql.is_a?(String) && sql.match?(/\ASELECT\b/i) && !sql.match?(/;|\x00|\bINTO\b|\/\*!/i)

        budget = [ authorize!, TIMEOUT ].min
        rows = []
        bytes = 0
        # Only interrupt driver I/O on this disposable connection. An incomplete
        # stream cannot be reused even if the consumer catches the exception.
        begin
          Timeout.timeout(budget) do
            @engine.each_row(@client, sql) do |row|
              bytes += row.sum { |key, value| key.to_s.bytesize + value.to_s.bytesize }
              raise Unavailable, "Database result limit exceeded" if rows.size >= MAX_ROWS || bytes > MAX_BYTES

              rows << row
            end
          end
          rows
        rescue Timeout::Error
          release
          raise Unavailable, "Database query timed out", cause: nil
        rescue StandardError
          release
          raise
        end
      end
    end

    private

    attr_reader :context, :consumer

    def summary(profile)
      # Discovery reports the profile setting, capped by the caller's read-only grant.
      writes = profile.allow_writes && profile.engine == "mysql" && !restricted? && consumer != SCHEDULED
      Summary.new(**profile.to_h.slice(*Summary.members).merge(allow_writes: writes))
    end

    def resolve(id)
      return unless id.to_s.match?(/\A[1-9]\d*\z/)

      authorized(id.to_s.to_i).first
    end

    def authorized(id, check_enabled: true)
      Credential.uncached { eligible_profiles(id, check_enabled) }
    end

    def eligible_profiles(id, check_enabled)
      return [] unless CredentialStore.enabled? && context&.user

      authorized_tool = context.permission_authorization["tool_name"]
      authorized_tool = "postgresql.read" if authorized_tool == "postgresql_read"
      # Historical MySQL credentials grant schema discovery but do not name
      # the metadata-only list tool. That mapping never authorizes a session.
      if authorized_tool && authorized_tool != consumer
        return [] unless id.nil? && authorized_tool == "mysql_db_browser_list_connections" && consumer == "mysql_db_browser_list_databases"
      end

      profiles = @profiles.call(id).select { |p| permitted_target?(p, check_enabled) }
      credentials = Credential.where(id: profiles.filter_map(&:credential_store_credential_id)).index_by(&:id)
      visibility = {}
      profiles.select do |profile|
        ref = profile.credential_store_credential_id
        if ref
          credential = credentials[ref]
          credential && broker(profile).permits?(credential, visibility:)
        else
          profile.engine == "mysql" && context.user.admin? && !restricted? && consumer != SCHEDULED
        end
      end
    end

    def restricted?
      context.role.in?([ Syrus::Host::AgentRole::COWORKER_CHAT, Syrus::Host::AgentRole::COWORKER ]) ||
        context.agent_actor.present? || context.granted_capabilities.any? || context.capability_scopes.any?
    end

    def permitted_target?(profile, check_enabled)
      engine = ENGINES[profile.engine]
      return false unless engine && engine.valid?(profile)
      if restricted?
        key = "#{profile.engine}.read"
        return false unless context.granted_capabilities.include?(key) && context.capability_scopes.key?(key)
        scope = context.capability_scopes[key]
        return false unless scope.nil? || Array(scope).map(&:to_s).include?(profile.id.to_s)
      end

      return context.surface == :api && context.role.nil? && !context.agent_actor if consumer == SCHEDULED
      return context.surface == :admin && context.role.nil? && context.user.admin? && !restricted? if consumer == engine::ADMIN

      AGENT_ROLES.fetch(context.surface, []).include?(context.role) && engine::TOOLS.include?(consumer) &&
        (!check_enabled || profile.agentic_access_enabled)
    end

    def writable?(profile)
      profile.allow_writes && !restricted? && consumer.in?([ Mysql::ADMIN, Mysql::QUERY ])
    end

    def invariant_broker(profile, credential)
      return broker(profile) if profile.engine == "postgresql" && credential.credential_type == Postgresql::TYPE

      type, tool = {
        "mysql" => [ Mysql::TYPE, context.surface == :admin ? Mysql::ADMIN : Mysql::QUERY ],
        "postgresql" => [ "data_invariants.postgresql", consumer ]
      }.fetch(profile.engine)
      Broker.new(context:, credential_ref: profile.credential_store_credential_id, type:,
        purpose: "Read Data Invariants target", tool_name: tool, target: { host: profile.host },
        expires_in: Broker::DEFAULT_LEASE_TTL, credential_validator: nil, attempt_metadata: {})
    end

    def broker(profile)
      Broker.new(context:, credential_ref: profile.credential_store_credential_id,
        type: ENGINES.fetch(profile.engine)::TYPE, purpose: "database session", tool_name: consumer,
        target: { host: profile.host }, expires_in: Broker::DEFAULT_LEASE_TTL,
        attempt_metadata: { profile_id: profile.id, engine: profile.engine },
        credential_validator: ->(credential) { self.class.grant_denial(credential, consumer, profile.host) })
    end

    def record_denial(id)
      return unless CredentialStore.enabled? && context&.user && id.to_s.match?(/\A[1-9]\d*\z/)

      surface = context.run? ? "workflow" : context.surface.to_s
      return unless CredentialAccessEvent::SURFACES.include?(surface)

      CredentialAccessEvent.record!(credential: nil, user: context.user, surface:, action: "use", result: "denied",
        purpose: "database session", denial_reason: "database connection unavailable", metadata: { profile_id: id.to_i })
    end

    def open_session(id, mysql_only: false, expected_updated_at: nil, &block)
      with_lease(id, mysql_only:, expected_updated_at:) do |profile, engine, password, check|
        engine.with_client(profile, password) { |client| block.call(client, engine, profile, password, check) }
      end
    end

    def with_lease(id, mysql_only: false, expected_updated_at: nil)
      profile = resolve(id)
      if !profile || (expected_updated_at && profile.updated_at != expected_updated_at)
        record_denial(id)
        raise Unavailable, "Database connection unavailable"
      end
      if mysql_only && (profile.engine != "mysql" || consumer == SCHEDULED)
        raise Unavailable, "Database connection unavailable"
      end

      engine = ENGINES.fetch(profile.engine)
      deadline = Time.current + Broker::DEFAULT_LEASE_TTL
      check = lambda do
        next unless resolve(profile.id) == profile

        remaining = deadline - Time.current
        remaining if remaining.positive?
      end
      if profile.credential_store_credential_id
        broker(profile).with_payload { |password, _| yield profile, engine, password, check }
      else
        legacy = Syrus::Host::MysqlConnection.find_by(id: profile.id, credential_store_credential_id: nil)
        raise Unavailable, "Database connection unavailable" unless legacy && legacy.updated_at == profile.updated_at

        yield profile, engine, legacy.password, check
      end
    rescue Broker::Error => e
      raise Unavailable, e.message, cause: nil
    end
  end
end
