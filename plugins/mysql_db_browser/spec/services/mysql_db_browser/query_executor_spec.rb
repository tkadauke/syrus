require "rails_helper"

RSpec.describe MysqlDbBrowser::QueryExecutor do
  let_it_be(:connection) { Factories.mysql_connection(host: "db.internal", port: 3307, username: "app", password: "s3cret", default_database: "app_prod") }
  let_it_be(:user) { Factories.user(admin: true) }
  before { Current.api_user = user }

  def fake_client(rows: [], columns: nil, affected_rows: 0, escape: ->(value) { value.to_s.gsub("'", "\\\\'") })
    result = instance_double(Mysql2::Result, fields: columns || rows.first&.keys || [])
    positional_rows = rows.map { |row| row.is_a?(Hash) ? row.values : row }
    allow(result).to receive(:each) { |&block| positional_rows.each(&block) }

    client = instance_double(Mysql2::Client, close: nil, affected_rows: affected_rows)
    allow(client).to receive(:escape, &escape)
    allow(client).to receive(:query).and_return(result)
    allow(client).to receive(:abandon_results!)
    client
  end

  def stub_client_factory(client)
    original = described_class.client_factory
    described_class.client_factory = ->(**) { client }
    original
  end

  around do |example|
    original = described_class.client_factory
    example.run
    described_class.client_factory = original
  end

  describe "#execute" do
    it "refuses a destination changed between loading the editor profile and opening its session" do
      selected = Factories.mysql_connection
      executor = described_class.new(selected)
      MysqlConnection.find(selected.id).update!(host: "replacement.example", updated_at: 1.minute.from_now)
      expect(Mysql2::Client).not_to receive(:new)
      expect { executor.execute("SELECT 1", user:) }.to raise_error(described_class::Unavailable)
    end

    it "keeps rejected SQL literals out of persisted audit rows without leasing a credential" do
      expect(Mysql2::Client).not_to receive(:new)
      [
        "UPDATE users SET password = 's3cret'",
        "SELECT 's3cret' INTO OUTFILE '/tmp/report'",
        "SELECT 's3cret', SLEEP(1)"
      ].each do |sql|
        expect { described_class.new(connection).execute(sql, user:) }.to raise_error(described_class::WriteNotAllowed)
        row = MysqlQueryAudit.last
        expect(row).to have_attributes(statement: "/* SQL rejected before execution */", success: false, error_message: be_present)
        expect(row.attributes.to_json).not_to include("s3cret")
      end
    end

    it "runs a SELECT, truncates to the row limit, and audits the attempt" do
      rows = [ { "id" => 1, "email" => "a@example.com" }, { "id" => 2, "email" => "b@example.com" } ]
      stub_client_factory(fake_client(rows: rows))

      payload = described_class.new(connection).execute("SELECT * FROM users", user: user, limit: 10)

      expect(payload[:available]).to be(true)
      expect(payload[:rows]).to eq(rows.map(&:values))
      expect(payload[:row_count]).to eq(2)
      expect(payload[:truncated]).to be(false)
      expect(payload[:read_only]).to be(true)

      audit = MysqlQueryAudit.last
      expect(audit.mysql_connection).to eq(connection)
      expect(audit.user).to eq(user)
      expect(audit.statement).to eq("SELECT * FROM users")
      expect(audit.success).to be(true)
      expect(audit.row_count).to eq(2)
    end

    it "preserves values from duplicate column names as positional rows" do
      client = fake_client(rows: [ [ 101, 202 ] ], columns: [ "id", "id" ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute(
        "SELECT jobs.id, workflows.id FROM jobs JOIN workflows ON workflows.job_id = jobs.id",
        user: user
      )

      expect(payload[:columns]).to eq([ "id", "id" ])
      expect(payload[:rows]).to eq([ [ 101, 202 ] ])
      expect(client).to have_received(:query).with(anything, hash_including(as: :array))
    end

    it "clamps to the requested limit and reports truncated when more rows exist" do
      rows = (1..5).map { |i| { "id" => i } }
      stub_client_factory(fake_client(rows: rows))

      payload = described_class.new(connection).execute("SELECT * FROM users", user: user, limit: 3)

      expect(payload[:rows].length).to eq(3)
      expect(payload[:row_count]).to eq(3)
      expect(payload[:truncated]).to be(true)
    end

    it "rejects non-SELECT statements on a read-only connection without opening a connection" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute("DELETE FROM users", user: user)
      }.to raise_error(described_class::WriteNotAllowed)

      audit = MysqlQueryAudit.last
      expect(audit.success).to be(false)
      expect(audit.read_only).to be(false)
      expect(audit.error_message).to be_present
    end

    it "keeps background coworkers read-only on write-enabled connections" do
      connection.update!(allow_writes: true)
      described_class.client_factory = ->(**) { raise "should not connect" }
      context = McpToolContext.new(surface: :run, role: AgentRole::COWORKER, user: user)

      expect {
        described_class.new(connection, context: context).execute("DELETE FROM users", user: user)
      }.to raise_error(described_class::WriteNotAllowed)
    end

    it "allows writes once the connection opts in" do
      connection.update!(allow_writes: true)
      stub_client_factory(fake_client(affected_rows: 4))

      payload = described_class.new(connection).execute("DELETE FROM users WHERE id = 1", user: user)

      expect(payload[:available]).to be(true)
      expect(payload[:affected_rows]).to eq(4)
      expect(payload[:read_only]).to be(false)
    end

    it "applies the current write permission to an existing executor" do
      connection.update!(allow_writes: true)
      executor = described_class.new(connection)
      client = fake_client(affected_rows: 1)
      stub_client_factory(client)
      expect(executor.execute("DELETE FROM users WHERE id = 1", user:)).to include(affected_rows: 1, read_only: false)

      connection.update!(allow_writes: false)
      expect { executor.execute("DELETE FROM users WHERE id = 2", user:) }.to raise_error(described_class::WriteNotAllowed)
      expect(client).not_to have_received(:query).with("DELETE FROM users WHERE id = 2", any_args)
      expect(MysqlQueryAudit.last).to have_attributes(mysql_connection: connection, read_only: false, success: false)
    end

    it "allows reads when write access is disabled" do
      stub_client_factory(fake_client(rows: [ { "id" => 1 } ]))

      payload = described_class.new(connection).execute("SELECT * FROM users", user: user)

      expect(payload).to include(available: true, read_only: true, rows: [ [ 1 ] ])
    end

    it "raises Unavailable and still audits nothing extra when the connection itself fails" do
      original = described_class.client_factory
      described_class.client_factory = ->(**) { raise Mysql2::Error, "Access denied for user 'app'@'db.internal'" }

      expect {
        described_class.new(connection).execute("SELECT 1", user: user)
      }.to raise_error(described_class::Unavailable)
    ensure
      described_class.client_factory = original
    end

    it "degrades a query-time error into an available:false payload instead of raising, and audits the failure" do
      client = instance_double(Mysql2::Client, close: nil)
      allow(client).to receive(:query) do |statement|
        next if [ "START TRANSACTION READ ONLY", "ROLLBACK" ].include?(statement)

        raise Mysql2::Error, "You have an error in your SQL syntax"
      end
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT * FROM", user: user)

      expect(payload[:available]).to be(false)
      expect(payload[:error]).to include(class: "Mysql2::Error", message: be_present)

      audit = MysqlQueryAudit.last
      expect(audit.success).to be(false)
      expect(audit.error_message).to eq(payload.dig(:error, :message))
      expect(client).to have_received(:query).with("ROLLBACK")
    end

    it "raises BlankStatement for an empty SQL string" do
      expect {
        described_class.new(connection).execute("   ", user: user)
      }.to raise_error(described_class::BlankStatement)
    end

    it "truncates long string values using safe_byteslice" do
      long_value = "x" * 3_000
      stub_client_factory(fake_client(rows: [ { "note" => long_value } ]))

      payload = described_class.new(connection).execute("SELECT note FROM notes", user: user)

      expect(payload[:rows].first.first.bytesize).to be <= described_class::MAX_VALUE_BYTES + "…".bytesize
      expect(payload[:rows].first.first).to end_with("…")
    end

    it "truncates each streamed value before retaining the row" do
      long_value = "x" * 60_000_000
      result = instance_double(Mysql2::Result, fields: [ "note" ])
      allow(result).to receive(:each) { |&block| block.call([ long_value ]) }
      client = instance_double(Mysql2::Client, close: nil)
      allow(client).to receive(:query).and_return(result)
      allow(client).to receive(:abandon_results!)
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT note FROM notes", user: user)

      expect(payload[:rows].first.first.bytesize).to be <= described_class::MAX_VALUE_BYTES + "…".bytesize
    end

    it "caps the aggregate retained result bytes" do
      rows = Array.new(500) { |i| { "id" => i, "note" => "x" * described_class::MAX_VALUE_BYTES } }
      client = fake_client(rows: rows)
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT id, note FROM notes", user: user, limit: 500)

      expect(payload[:truncated]).to be(true)
      expect(payload[:rows].sum { |row| row.sum { |key, value| key.to_s.bytesize + value.to_s.bytesize } }).to be <= described_class::MAX_RESULT_BYTES
      expect(client).not_to have_received(:query).with("ROLLBACK")
    end

    # Regression: a SELECT that hit its row limit left the rest of the stream
    # unread, the ROLLBACK that followed failed with MySQL's "Commands out of
    # sync", and that error replaced the (truncated) result.
    it "returns a truncated result instead of failing on the unread rest of the stream" do
      result = instance_double(Mysql2::Result, fields: [ "id" ])
      stream_open = false
      allow(result).to receive(:each) do |&block|
        stream_open = true
        (1..200).each { |i| block.call([ i ]) }
        stream_open = false
      end
      client = instance_double(Mysql2::Client, close: nil)
      allow(client).to receive(:query) do |sql, *|
        raise Mysql2::Error, "Commands out of sync; you can't run this command now" if stream_open
        sql.start_with?("SELECT") ? result : nil
      end
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT id FROM files", user: user, limit: 120)

      expect(payload[:available]).to be(true)
      expect(payload[:row_count]).to eq(120)
      expect(payload[:truncated]).to be(true)
      expect(client).to have_received(:close)
    end

    it "never lets a failed ROLLBACK replace a complete read-only result" do
      client = fake_client(rows: [ { "id" => 1 } ])
      allow(client).to receive(:query).with("ROLLBACK").and_raise(Mysql2::Error, "Lost connection to MySQL server")
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT id FROM users", user: user)

      expect(payload[:available]).to be(true)
      expect(payload[:rows]).to eq([ [ 1 ] ])
    end

    it "persists a bounded pending audit before executing and finalizes it afterward" do
      statement = "SELECT 1 /* #{'x' * 70_000} */"
      client = fake_client(rows: [ { "1" => 1 } ])
      allow(client).to receive(:query) do
        expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: MysqlDbBrowser::QueryAudit::PENDING_MESSAGE)
        fake_client(rows: [ { "1" => 1 } ]).query("SELECT 1")
      end
      stub_client_factory(client)

      described_class.new(connection).execute(statement, user: user)

      expect(MysqlQueryAudit.last.statement.bytesize).to eq(MysqlDbBrowser::QueryAudit::MAX_STATEMENT_BYTES)
      expect(MysqlQueryAudit.last).to have_attributes(success: true, error_message: nil)
    end

    it "fails closed when the audit cannot be created" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)
      allow(MysqlQueryAudit).to receive(:create!).and_raise(ActiveRecord::RecordInvalid)

      expect {
        described_class.new(connection).execute("SELECT * FROM users", user: user)
      }.to raise_error(ActiveRecord::RecordInvalid)
      expect(client).not_to have_received(:query)
    end

    it "audits non-Mysql2 execution errors before re-raising them" do
      client = instance_double(Mysql2::Client, close: nil)
      failure = RuntimeError.new("driver failure")
      allow(client).to receive(:query).and_raise(failure)
      stub_client_factory(client)

      expect {
        described_class.new(connection).execute("SELECT 1", user: user)
      }.to raise_error(failure)
      expect(MysqlQueryAudit.last).to have_attributes(success: false, error_message: failure.message)
    end

    it "safely bounds an oversized error message without masking the original exception" do
      failure = RuntimeError.new("é" * 40_000)
      client = instance_double(Mysql2::Client, close: nil)
      allow(client).to receive(:query).and_raise(failure)
      stub_client_factory(client)

      expect {
        described_class.new(connection).execute("SELECT 1", user: user)
      }.to raise_error { |error| expect(error).to equal(failure) }

      audit = MysqlQueryAudit.last
      expect(audit.success).to be(false)
      expect(audit.error_message.bytesize).to be <= MysqlDbBrowser::QueryAudit::MAX_ERROR_MESSAGE_BYTES
      expect(audit.error_message).to be_valid_encoding
      expect(audit.error_message).not_to eq(MysqlDbBrowser::QueryAudit::PENDING_MESSAGE)
    end

    it "fails closed when no acting user is available" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)

      expect {
        described_class.new(connection).execute("SELECT * FROM users", user: nil)
      }.to raise_error(ArgumentError)
      expect(client).not_to have_received(:query)
    end

    it "adds a MAX_EXECUTION_TIME hint to SELECT statements but not to WITH ... CTEs" do
      client = fake_client(rows: [])
      stub_client_factory(client)
      executor = described_class.new(connection)

      executor.execute("SELECT * FROM users", user: user)
      expect(client).to have_received(:query).with(a_string_starting_with("SELECT /*+ MAX_EXECUTION_TIME("), any_args)

      executor.execute("WITH t AS (SELECT 1) SELECT * FROM t", user: user)
      expect(client).to have_received(:query).with("WITH t AS (SELECT 1) SELECT * FROM t", any_args)
    end

    it "treats SHOW and DESCRIBE statements as read-only diagnostics" do
      client = fake_client(rows: [ { "Name" => "users" } ])
      stub_client_factory(client)
      executor = described_class.new(connection)

      show_payload = executor.execute("SHOW TABLES", user: user)
      describe_payload = executor.execute("DESCRIBE users", user: user)

      expect(show_payload[:read_only]).to be(true)
      expect(describe_payload[:read_only]).to be(true)
      expect(client).to have_received(:query).with("SHOW TABLES", any_args)
      expect(client).to have_received(:query).with("DESCRIBE users", any_args)
    end

    it "treats EXPLAIN diagnostics as read-only and audits them without requiring write access" do
      client = fake_client(rows: [ { "select_type" => "SIMPLE", "table" => "users" } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute("EXPLAIN SELECT * FROM users", user: user)

      expect(payload[:read_only]).to be(true)
      expect(client).to have_received(:query).with("EXPLAIN SELECT * FROM users", any_args)

      audit = MysqlQueryAudit.last
      expect(audit.statement).to eq("EXPLAIN SELECT * FROM users")
      expect(audit.read_only).to be(true)
      expect(audit.success).to be(true)
    end

    it "treats a WITH ... SELECT CTE as read-only without requiring write access" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute("WITH x AS (SELECT 1 AS id) SELECT * FROM x", user: user)

      expect(payload[:read_only]).to be(true)
      expect(payload).to include(available: true, rows: [ [ 1 ] ])
    end

    it "rejects a WITH ... DELETE CTE on a read-only connection instead of misclassifying it as read-only" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute(
          "WITH x AS (SELECT 1) DELETE FROM some_table WHERE id IN (SELECT id FROM x)",
          user: user
        )
      }.to raise_error(described_class::WriteNotAllowed)

      audit = MysqlQueryAudit.last
      expect(audit.success).to be(false)
      expect(audit.read_only).to be(false)
    end

    it "rejects a WITH ... UPDATE CTE on a read-only connection" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute(
          "WITH x AS (SELECT 1) UPDATE some_table SET flag = 1 WHERE id IN (SELECT id FROM x)",
          user: user
        )
      }.to raise_error(described_class::WriteNotAllowed)
    end

    it "ignores quotes inside MySQL comments while classifying WITH ... DML" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      statements = [
        "WITH a AS (SELECT 1 /* ' */) DELETE FROM t -- ' ) SELECT 1",
        "WITH a AS (SELECT 1 /* ' */) UPDATE t SET x=1 # ' ) SELECT 1"
      ]

      statements.each do |statement|
        previous_id = MysqlQueryAudit.maximum(:id)
        expect {
          described_class.new(connection).execute(statement, user: user)
        }.to raise_error(described_class::WriteNotAllowed)
        audit = MysqlQueryAudit.last
        expect(audit&.id).not_to eq(previous_id), "Missing rejection audit for #{statement}"
        expect(audit).to have_attributes(mysql_connection: connection, success: false, read_only: false)
      end
    end

    it "rejects MySQL executable comments instead of treating their contents as inert" do
      described_class.client_factory = ->(**) { raise "should not connect" }
      statement = "WITH a AS (SELECT 1 /*!80000 ) DELETE FROM t -- */ ) SELECT 1"

      expect {
        described_class.new(connection).execute(statement, user: user)
      }.to raise_error(described_class::WriteNotAllowed)

      audit = MysqlQueryAudit.last
      expect(audit.statement).to eq("/* SQL rejected before execution */")
      expect(audit.read_only).to be(false)
      expect(audit.success).to be(false)
    end

    it "does not mistake an executable-comment marker inside a string or inert comment for executable SQL" do
      client = fake_client(rows: [ { "value" => "/*!" } ])
      stub_client_factory(client)

      string_payload = described_class.new(connection).execute("SELECT '/*!' AS value", user: user)
      comment_payload = described_class.new(connection).execute("SELECT 1 /* text /*! still inert */", user: user)

      expect(string_payload[:read_only]).to be(true)
      expect(comment_payload[:read_only]).to be(true)
    end

    it "still treats comments containing unmatched parentheses and quotes inside a read-only CTE as read-only" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute(
        "WITH a AS (SELECT 1 /* unmatched ) and ' */), b AS (SELECT 2 -- unmatched ) and '\n) SELECT * FROM a, b",
        user: user
      )

      expect(payload[:read_only]).to be(true)
    end

    it "rejects a WITH ... INSERT CTE on a read-only connection" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute(
          "WITH x AS (SELECT 1 AS id) INSERT INTO some_table (id) SELECT id FROM x",
          user: user
        )
      }.to raise_error(described_class::WriteNotAllowed)
    end

    it "runs a WITH ... DELETE CTE as a write once the connection opts in" do
      connection.update!(allow_writes: true)
      stub_client_factory(fake_client(affected_rows: 2))

      payload = described_class.new(connection).execute(
        "WITH x AS (SELECT 1) DELETE FROM some_table WHERE id IN (SELECT id FROM x)",
        user: user
      )

      expect(payload[:available]).to be(true)
      expect(payload[:read_only]).to be(false)
      expect(payload[:affected_rows]).to eq(2)
    end

    it "resolves the terminal statement past multiple CTE definitions, including ones with parens/commas in string literals" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute(
        "WITH a AS (SELECT 'x, (y)' AS note), b (id) AS (SELECT id FROM t) SELECT * FROM a, b",
        user: user
      )

      expect(payload[:read_only]).to be(true)
    end

    it "treats an unparseable WITH statement as non-read-only rather than assuming safety" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute("WITH 1 broken nonsense", user: user)
      }.to raise_error(described_class::WriteNotAllowed)
    end

    it "allows EXPLAIN ANALYZE for read statements but still rejects unrelated non-read statements" do
      client = fake_client(rows: [ { "EXPLAIN" => "-> Table scan on users" } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute("EXPLAIN ANALYZE SELECT * FROM users", user: user)

      expect(payload[:read_only]).to be(true)
      expect(client).to have_received(:query).with("EXPLAIN ANALYZE SELECT * FROM users", any_args)

      expect {
        described_class.new(connection).execute("EXPLAIN CONNECTION 12", user: user)
      }.to raise_error(described_class::WriteNotAllowed)

      expect {
        described_class.new(connection).execute("EXPLAIN ANALYZE UPDATE users SET name = 'x'", user: user)
      }.to raise_error(described_class::WriteNotAllowed)

      expect {
        described_class.new(connection).execute(
          "EXPLAIN ANALYZE WITH a AS (SELECT 1) DELETE users FROM users JOIN a",
          user: user
        )
      }.to raise_error(described_class::WriteNotAllowed)
    end

    it "executes classified reads inside a server-enforced read-only transaction" do
      client = fake_client(rows: [ { "id" => 1 } ])
      stub_client_factory(client)

      described_class.new(connection).execute("SELECT * FROM users", user: user)

      expect(client).to have_received(:query).with("START TRANSACTION READ ONLY").ordered
      expect(client).to have_received(:query).with(a_string_starting_with("SELECT /*+ MAX_EXECUTION_TIME("), any_args).ordered
      expect(client).to have_received(:query).with("ROLLBACK").ordered
    end

    it "rejects SELECT ... INTO OUTFILE without opening a connection, even though it's otherwise a SELECT" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute("SELECT * FROM users INTO OUTFILE '/tmp/users.csv'", user: user)
      }.to raise_error(described_class::FilesystemWriteNotAllowed)

      audit = MysqlQueryAudit.last
      expect(audit.success).to be(false)
      expect(audit.read_only).to be(false)
      expect(audit.error_message).to be_present
    end

    it "rejects SELECT ... INTO DUMPFILE even on a connection with write access enabled" do
      connection.update!(allow_writes: true)
      described_class.client_factory = ->(**) { raise "should not connect" }

      expect {
        described_class.new(connection).execute("SELECT * FROM users LIMIT 1 INTO DUMPFILE '/tmp/row.dat'", user: user)
      }.to raise_error(described_class::FilesystemWriteNotAllowed)
    end

    it "rejects filesystem writes when MySQL comments separate INTO from OUTFILE or DUMPFILE" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      [
        "SELECT 'x' INTO/**/OUTFILE '/tmp/x'",
        "SELECT 'x' INTO # comment\nOUTFILE '/tmp/x'",
        "SELECT 'x' INTO /*! */DUMPFILE '/tmp/x'",
        "SELECT 'x' INTO /*!50000 OUTFILE */ '/tmp/x'"
      ].each do |statement|
        expect {
          described_class.new(connection).execute(statement, user: user)
        }.to raise_error(described_class::FilesystemWriteNotAllowed), statement
      end
    end

    it "does not treat comment markers inside string literals as token separators" do
      client = fake_client(rows: [ { "value" => "INTO OUTFILE" } ])
      stub_client_factory(client)

      payload = described_class.new(connection).execute("SELECT 'INTO OUTFILE' AS value", user: user)

      expect(payload[:read_only]).to be(true)
      expect(client).to have_received(:query).with(
        a_string_starting_with("SELECT /*+ MAX_EXECUTION_TIME("),
        any_args
      )
    end

    it "rejects locking reads and lock/sleep functions without opening a connection" do
      described_class.client_factory = ->(**) { raise "should not connect" }

      [
        "SELECT * FROM users FOR UPDATE",
        "SELECT * FROM users FOR /* c */ SHARE",
        "SELECT * FROM users LOCK IN SHARE MODE",
        "SELECT GET_LOCK('x', 60)",
        "SELECT sleep (30)",
        "SELECT BENCHMARK(1000000000, MD5('a'))"
      ].each do |statement|
        expect {
          described_class.new(connection).execute(statement, user: user)
        }.to raise_error(described_class::LockingStatementNotAllowed), statement
      end
    end

    it "does not refuse a read because quoted text mentions a lock or sleep" do
      client = fake_client(rows: [ { "note" => "x" } ])
      described_class.client_factory = ->(**) { client }

      payload = described_class.new(connection).execute("SELECT 'FOR UPDATE SLEEP(1)' AS note", user: user)

      expect(payload[:read_only]).to be(true)
    end

    it "classifies FilesystemWriteNotAllowed as a WriteNotAllowed so existing callers' rescues still catch it" do
      expect(described_class::FilesystemWriteNotAllowed.ancestors).to include(described_class::WriteNotAllowed)
    end
  end

  describe "#execute_select" do
    it "yields the connected client so the caller can build a SQL string with the same escaper" do
      rows = [ { "id" => 1 } ]
      client = fake_client(rows: rows)
      stub_client_factory(client)

      payload = described_class.new(connection).execute_select(user: user) do |yielded_client|
        expect(yielded_client.escape("value")).to eq("value")
        "SELECT * FROM users"
      end

      expect(client).to have_received(:escape).with("value")
      expect(payload[:available]).to be(true)
      expect(payload[:read_only]).to be(true)
    end
  end
end
