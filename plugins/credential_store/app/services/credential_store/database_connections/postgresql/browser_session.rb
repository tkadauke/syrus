module CredentialStore
  # The browser gets positional rows (including duplicate field names), never
  # a driver, a connection string, or a way to end the read-only transaction.
  class DatabaseConnections::Postgresql::BrowserSession < DatabaseConnections::Session
    class QueryError < DatabaseConnections::Unavailable; end

    def initialize(profile, check, password)
      super(nil, check)
      @profile = profile
      @password = password
      @binds = []
    end

    def release
      @profile = @password = nil
      @binds.clear
      super
    end

    def redact(value)
      @password.present? ? value.gsub(@password, "[credential redacted]") : value
    end

    def bind(value)
      @binds << value
      "$#{@binds.length}"
    end

    def stream(sql, binds = @binds, limit: nil)
      engine = DatabaseConnections::Postgresql
      raise DatabaseConnections::Unavailable unless engine::ReadStatement.allowed?(sql)

      budget = [ authorize!, DatabaseConnections::TIMEOUT ].min
      request = { options: engine.options(@profile, @password), schemas: engine.schemas(@profile),
        sql:, binds:, limit: limit || 16_032 }
      result = read_isolated(request, budget)
      raise QueryError, "PostgreSQL query timed out or cancelled" if result[:error] == "timeout"
      raise QueryError, "PostgreSQL row exceeds the result limit" if result[:error] == "oversized"
      raise QueryError, "PostgreSQL query failed" if result[:error]
      raise QueryError, "Catalog result too large" if limit.nil? && result[:truncated]

      fields = result.fetch(:fields)
      yield fields, nil
      result.fetch(:rows).each { |row| yield fields, row }
      result.fetch(:truncated)
    end

    private

    # Only a fixed entry point and the installed driver path go on argv.
    # The lease, statement and binds travel over stdin. Allow for JSON escaping
    # and separators in the bounded response, and never relay driver stderr.
    def read_isolated(request, budget)
      paths = Gem.loaded_specs.fetch("pg").full_require_paths.join(File::PATH_SEPARATOR)
      capture = Syrus::Host::ProcessRunner.new(
        command: [ RbConfig.ruby, "-I", paths, PostgresqlReader::ENTRY_POINT ], env: {}, stdin_data: JSON.generate(request),
        mounts: Syrus::Host::ProcessRunner.probe_mounts, network: "agent", kind: "diagnostic",
        run: Thread.current[:syrus_current_run], chat_session: Thread.current[:syrus_current_chat_session],
        timeout: budget, kill_grace_seconds: 0.2
      ).capture(limit: 8_000_000)
      return { error: "timeout" } if capture.result.timed_out?
      return { error: "failed" } unless capture.success? && !capture.stdout_truncated

      JSON.parse(capture.stdout, symbolize_names: true)
    rescue JSON::JSONError, SystemCallError
      { error: "failed" }
    end
  end
end
