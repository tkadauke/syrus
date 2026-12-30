require "rails_helper"

RSpec.describe SyrusDev::SqlExplain do
  it "wraps database explain failures in a user-facing error" do
    expect {
      described_class.call(sql: "SELECT * FROM missing_table")
    }.to raise_error(described_class::Error) { |error|
      expect(error.cause).to be_a(ActiveRecord::StatementInvalid)
    }
  end

  # Simulate successful MySQL execution so adapter errors cannot masquerade as validation.
  before(:example, :mysql_explain) do
    connection = ActiveRecord::Base.connection
    allow(connection).to receive(:adapter_name).and_return("Mysql2")
    allow(connection).to receive(:execute).and_call_original
    allow(connection).to receive(:execute).with(/\ASET SESSION max_execution_time/).and_return(nil)
    allow(connection).to receive(:select_all).and_call_original
    allow(connection).to receive(:select_all).with(/\AEXPLAIN /).and_return(ActiveRecord::Result.new([], []))
  end

  it "rejects MySQL clauses and functions that are unsafe for EXPLAIN ANALYZE", :mysql_explain do
    expect {
      described_class.call(sql: "SELECT SLEEP(1)", analyze: true)
    }.to raise_error(described_class::Error)

    expect {
      described_class.call(sql: "SELECT * FROM users FOR SHARE", analyze: true)
    }.to raise_error(described_class::Error)
  end

  it "does not classify text in literals, quoted identifiers, or comments as executable SQL", :mysql_explain do
    harmless_queries = [
      "SELECT 'update; sleep(1)' AS status",
      "SELECT `delete` FROM users",
      "SELECT 1 /* update; SLEEP(1) */",
      "SELECT 1 -- delete; SLEEP(1)\n"
    ]

    harmless_queries.each do |sql|
      expect(described_class.call(sql: sql, analyze: true)).to have_attributes(mode: "analyze", analyze_safe: true)
    end
  end

  it "still rejects executable mutating keywords, unsafe functions, and multiple statements", :mysql_explain do
    expect {
      described_class.call(sql: "WITH changed AS (DELETE FROM users RETURNING *) SELECT * FROM changed")
    }.to raise_error(described_class::Error)

    expect {
      described_class.call(sql: "SELECT 1; SELECT 2")
    }.to raise_error(described_class::Error)

    expect {
      described_class.call(sql: "SELECT 1; DELETE FROM users")
    }.to raise_error(described_class::Error)

    expect {
      described_class.call(sql: "SELECT /* harmless */ SLEEP(1)", analyze: true)
    }.to raise_error(described_class::Error)

    expect {
      described_class.call(sql: "SELECT 1 /*!; DELETE FROM users */")
    }.to raise_error(described_class::Error)
  end

  it "rejects quote escapes whose tokenization depends on the MySQL SQL mode", :mysql_explain do
    sql = "SELECT 'safe\\' + SLEEP(5) -- '"

    expect {
      described_class.call(sql: sql, analyze: true)
    }.to raise_error(described_class::Error)
  end
end
