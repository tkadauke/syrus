module CredentialStore
  # The browser gets positional rows (including duplicate field names), never
  # a driver, a connection string, or a way to end the read-only transaction.
  class DatabaseConnections::Postgresql::BrowserSession < DatabaseConnections::Session
    class QueryError < DatabaseConnections::Unavailable; end

    def initialize(client, check, password)
      super(client, check)
      @password = password
      @binds = []
    end

    def release
      @password = nil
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

    def stream(sql, binds = @binds)
      budget = [ authorize!, DatabaseConnections::TIMEOUT ].min
      raise DatabaseConnections::Unavailable unless DatabaseConnections::Postgresql::ReadStatement.allowed?(sql)

      complete = false
      begin
        Timeout.timeout(budget) do
          @client.send_query_params(sql, binds)
          @client.set_single_row_mode
          while (result = @client.get_result)
            begin
              result.check
              yield result.fields, result.values.first
            ensure
              result.clear
            end
          end
          complete = true
        end
      rescue Timeout::Error, PG::QueryCanceled
        raise QueryError, "PostgreSQL query timed out or cancelled", cause: nil
      rescue PG::Error, ArgumentError
        raise QueryError, "PostgreSQL query failed", cause: nil
      ensure
        unless complete
          cancel
          release
        end
      end
    end

    private

    def cancel
      @client.cancel
    rescue PG::Error, IOError
      # A disconnected backend is already being discarded by the lease.
      nil
    end
  end
end
