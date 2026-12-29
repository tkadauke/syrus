require_relative "../../../../lib/credential_store/postgresql_reader"

module CredentialStore
  class DatabaseConnections::Postgresql
    TYPE = "credential_store.postgresql_connection".freeze
    ADMIN = "postgresql.admin".freeze
    TOOLS = %w[postgresql.read].freeze

    def self.valid?(profile)
      profile.tls_mode == "verify_full" && profile.host.to_s.match?(/\A[a-zA-Z0-9_.:-]+\z/) &&
        profile.default_database.present? && !profile.default_database.match?(/=|\x00|\Apostgres(ql)?:/i) &&
        profile.port.in?(1..65_535) && profile.username.present? &&
        (profile.search_path.nil? || profile.search_path.is_a?(Array)) &&
        schemas(profile).all? { |name| name.is_a?(String) && name.present? && !name.include?("\0") }
    end

    def self.schemas(profile)
      [ profile.default_schema, *profile.search_path ].compact.uniq
    end

    def self.with_invariant_session(profile, password, timeout_ms, check)
      load_driver
      settings = options(profile, password)
      settings[:connect_timeout] = [ settings[:connect_timeout], timeout_ms.fdiv(1000).ceil ].min
      settings[:options] += " -c client_encoding=UTF8 -c search_path=public -c default_transaction_read_only=on"
      PG.connect(**settings) do |client|
        client.set_notice_processor { |_| nil }
        yield DatabaseConnections::InvariantSession::Postgresql.new(client, check)
      end
    end

    def self.with_client(profile, password, &block)
      load_driver
      connect(profile, password, &block)
    end

    def self.options(profile, password)
      { host: profile.host, port: profile.port, user: profile.username, password:,
        dbname: profile.default_database, sslmode: "verify-full", gssencmode: "disable",
        sslrootcert: ENV.fetch("PGSSLROOTCERT", OpenSSL::X509::DEFAULT_CERT_FILE),
        connect_timeout: DatabaseConnections::TIMEOUT, options: "-c statement_timeout=5000 -c lock_timeout=5000" }
    end

    def self.connect(profile, password)
      PostgresqlReader.connect(options(profile, password), schemas(profile)) { |client| yield client, self }
    rescue PG::Error, DatabaseConnections::Unavailable
      raise DatabaseConnections::Unavailable, "PostgreSQL connection unavailable", cause: nil
    end

    def self.load_driver
      require "pg"
    rescue LoadError
      raise DatabaseConnections::Unavailable, "PostgreSQL driver unavailable", cause: nil
    end

    def self.read_only(client) = client.exec("BEGIN READ ONLY")

    def self.each_row(client, sql, &block)
      client.send_query_params(sql, [])
      client.set_single_row_mode
      while (result = client.get_result)
        begin
          result.check
          result.each(&block)
        ensure
          result.clear
        end
      end
    end

    def self.probe(client) = client.exec("SELECT 1")
  end
end
