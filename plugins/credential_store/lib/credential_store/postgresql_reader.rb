# This file also runs as a standalone reader. Keep it independent of Rails.
module CredentialStore
  module PostgresqlReader
    ENTRY_POINT = File.expand_path(__FILE__).freeze
    MAX_BYTES = 1_000_000
    MAX_CELLS = 250_000

    def self.connect(options, schemas)
      client = PG.connect(options)
      if schemas.any?
        path = schemas.map { |name| client.quote_ident(name) }.join(", ")
        client.exec_params("SELECT pg_catalog.set_config('search_path', $1, false)", [ path ])
        raise PG::Error unless client.exec("SELECT pg_catalog.current_schema()").getvalue(0, 0) == schemas.first
      end
      yield client
    ensure
      client&.finish
    end

    def self.read(options:, schemas:, sql:, binds:, limit:)
      connect(options, schemas) do |client|
        client.exec("BEGIN READ ONLY")
        client.send_query_params(sql, binds)
        client.set_single_row_mode
        collect(client, limit)
      end
    rescue PG::QueryCanceled
      { error: "timeout" }
    rescue PG::Error, ArgumentError
      { error: "failed" }
    end

    def self.collect(client, limit)
      fields = nil
      rows = []
      remaining = MAX_BYTES
      while (result = client.get_result)
        begin
          result.check
          unless fields
            fields = result.fields
            remaining -= fields.sum(&:bytesize)
          end
          next if result.ntuples.zero?

          # Inspect lengths in libpq before copying any field into Ruby.
          size = fields.each_index.sum { |i| result.getlength(0, i) }
          if rows.size >= limit || size > remaining || (rows.size + 1) * fields.size > MAX_CELLS
            client.cancel
            return { error: "oversized" } if rows.empty?

            return { fields:, rows:, truncated: true }
          end
          remaining -= size
          rows << result.values.first
        ensure
          result.clear
        end
      end
      { fields:, rows:, truncated: false }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  # Single-row mode still allocates an entire wire row inside libpq. Bound
  # the address space before opening the socket, including native buffers.
  # Ruby reserves a platform-dependent amount of virtual address space.
  require "etc"
  baseline = if File.exist?("/proc/self/statm")
    Integer(File.read("/proc/self/statm").split.first) * Etc.sysconf(Etc::SC_PAGESIZE)
  else
    0
  end
  Process.setrlimit(:AS, [ baseline + 96 * 1024 * 1024, Process.getrlimit(:AS).first ].min)
  Process.setrlimit(:CORE, 0)
  require "json"
  require "pg"
  request = JSON.parse(STDIN.read, symbolize_names: true)
  STDOUT.write(JSON.generate(CredentialStore::PostgresqlReader.read(**request)))
end
