require "mysql2"

module CredentialStore
  class DatabaseConnections::Mysql
    TYPE = "mysql_db_browser.connection".freeze
    ADMIN = "mysql_db_browser_admin".freeze
    QUERY = "mysql_db_browser_execute_query".freeze
    TOOLS = %w[mysql_db_browser_list_databases mysql_db_browser_list_tables mysql_db_browser_describe_table mysql_db_browser_execute_query].freeze

    # Never hand the browser the driver (which also exposes connection
    # parameters). Streaming reads already bracket themselves with a read-only
    # transaction. Schema inspection uses one implicit transaction per socket.
    class BrowserSession < DatabaseConnections::Session
      def initialize(client, password, check, writable)
        super(client, check)
        @password = password
        @writable = writable
      end

      def release
        @password = nil
        super
      end

      def redact(value)
        @password.present? ? value.gsub(@password, "[credential redacted]") : value
      end

      def escape(value) = @client.escape(value)
      def affected_rows = @client.affected_rows

      def query(sql, **options)
        authorize! unless sql == "ROLLBACK"
        if sql == "START TRANSACTION READ ONLY"
          result = @client.query(sql, **options)
          @transaction = true
          return result
        elsif sql == "ROLLBACK"
          @transaction = false
        elsif !@writable
          unless sql.match?(/\A(?:SELECT|WITH|SHOW|DESC|DESCRIBE|EXPLAIN)\b/i)
            raise DatabaseConnections::Unavailable, "Database connection is read-only"
          end
          unless @transaction
            DatabaseConnections::Mysql.read_only(@client)
            @transaction = true
          end
        end
        @client.query(sql, **options)
      rescue Mysql2::Error => e
        raise Mysql2::Error, redact(e.message), cause: nil
      end
    end

    # mysql2 ignores the native setter's result. Only zero confirms that
    # the library accepted the option. Guard connect too if parsing skips it.
    class VerifiedClient < Mysql2::Client
      private

      def ssl_mode=(mode)
        @identity_mode_applied = mode == SSL_MODE_VERIFY_IDENTITY && mode.positive? && super == 0
      end

      def connect(...)
        raise Mysql2::Error, "Verified TLS is unavailable" unless @identity_mode_applied

        super
      end
    end

    def self.connect(options)
      client = options.key?(:ssl_mode) ? VerifiedClient : Mysql2::Client
      client.new(**options)
    end

    def self.tls(mode)
      return {} if mode.nil? # Preserve the driver defaults for legacy connections.
      unless mode == "verify_full" && Mysql2::Client::SSL_MODE_VERIFY_IDENTITY.positive?
        raise Mysql2::Error, "Verified TLS is unavailable"
      end

      { ssl_mode: :verify_identity }
    end

    class_attribute :client_factory, default: method(:connect)

    def self.valid?(profile)
      profile.host.present? && !profile.host.match?(/[\s,\/\x00]/) && profile.port.in?(1..65_535) &&
        profile.username.present? && [ nil, "verify_full" ].include?(profile.tls_mode)
    end

    def self.with_invariant_session(profile, password, timeout_ms, check)
      seconds = timeout_ms.fdiv(1000).ceil
      client = client_factory.call(**tls(profile.tls_mode), host: profile.host, port: profile.port,
        database: profile.default_database, username: profile.username, password: password,
        connect_timeout: [ DatabaseConnections::TIMEOUT, seconds ].min, read_timeout: seconds, write_timeout: seconds,
        reconnect: false, local_infile: false, encoding: "utf8mb4")
      yield DatabaseConnections::InvariantSession::Mysql.new(client, check)
    ensure
      client&.close
    end

    def self.with_client(profile, password)
      raise DatabaseConnections::Unavailable, "Invalid MySQL target" unless valid?(profile)

      timeout = DatabaseConnections::TIMEOUT
      client = client_factory.call(**tls(profile.tls_mode), host: profile.host, port: profile.port,
        username: profile.username, password:, database: profile.default_database.presence,
        connect_timeout: timeout, read_timeout: timeout, write_timeout: timeout, reconnect: false)
      yield client, self
    rescue Mysql2::Error => e
      message = password.present? ? e.message.gsub(password, "[redacted]") : e.message
      raise DatabaseConnections::Unavailable, message, cause: nil
    ensure
      client&.close
    end

    def self.read_only(client) = client.query("START TRANSACTION READ ONLY")

    def self.each_row(client, sql, &block)
      client.query(sql, stream: true, cache_rows: false).each(&block)
    end

    def self.probe(client) = client.query("SELECT 1")
  end
end
