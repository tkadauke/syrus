require "rails_helper"
require "active_record/connection_adapters/mysql2_adapter"
require_relative "../db/migrate/20261228194418_create_data_invariants_records"

RSpec.describe CreateDataInvariantsRecords do
  it "quotes the reserved SQL column in the MySQL version check" do
    # Compile the real MySQL DDL without connecting to a server in the SQLite suite.
    adapter = ActiveRecord::ConnectionAdapters::Mysql2Adapter.new({})
    allow(adapter).to receive(:database_version).and_return(ActiveRecord::ConnectionAdapters::AbstractAdapter::Version.new("8.4.0"))
    allow(adapter).to receive(:quote_string) { |value| Mysql2::Client.escape(value) }
    statements = []
    allow(adapter).to receive(:execute) { |sql| statements << sql }
    migration = described_class.new
    migration.suppress_messages { migration.exec_migration(adapter, :up) }

    expect(statements).to include(a_string_including("CREATE TABLE IF NOT EXISTS `data_invariants_rule_versions`",
      "length(trim(`sql`)) > 0"))
  end
end
