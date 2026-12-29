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

require_relative "../db/migrate/20261228232756_add_lifecycle_to_data_invariants_rules"

RSpec.describe AddLifecycleToDataInvariantsRules do
  it "preserves enabled and previously checked versions on upgrade without promoting untested drafts" do
    target = DataInvariants::Target.create!(name: "Local", adapter: "syrus")
    live, suspended, draft = %w[Live Suspended Draft].map do |name|
      rule = target.rules.create!(name: name)
      rule.versions.build(number: 1, sql: "SELECT 1").save!(validate: false)
      rule
    end
    live.update_column(:enabled, true)
    suspended.checks.create!(rule_version: suspended.current_version, target: target, trigger_kind: "manual",
      scheduled_at: Time.current, started_at: Time.current, state: "completed")
    migration = described_class.new
    migration.suppress_messages { 2.times { migration.up } }
    expect(live.reload.active_version).to eq(live.current_version)
    expect(suspended.reload.state).to eq("disabled")
    expect(suspended.active_version).to eq(suspended.current_version)
    expect(draft.reload.state).to eq("draft")
  end
end
