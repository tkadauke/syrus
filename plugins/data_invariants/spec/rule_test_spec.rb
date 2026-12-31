require "rails_helper"

RSpec.describe DataInvariants::RuleTest do
  let_it_be(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user) }
  let(:credential) do
    CredentialStore::Credential.create!(name: "Reporting", credential_type: "database",
      scope_type: "instance", created_by: user, payload: "private connection")
  end
  let(:target) { DataInvariants::Target.create!(name: "Reporting", adapter: "mysql", credential_id: credential.id) }
  let(:rule) { target.rules.create!(name: "Owners") }
  let(:database) { target.database(context: context) }
  let(:options) do
    { rule: rule, context: context, adapter: "mysql", sql: "SELECT id, note FROM accounts ORDER BY id",
      identity_columns: [ "id" ], settings: { evidence_columns: [ "note" ] } }
  end
  let(:fields) { %w[id note] }
  let(:rows) { [ { "id" => "private-id", "note" => "private evidence" } ] }
  let(:passes) { [ rows, rows ] }
  let(:plan) { [ { "type" => "ALL", "key" => nil, "Extra" => "private plan" } ] }

  before do
    adapter = database
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, context: context).and_return(adapter)
    allow(database).to receive(:preview) do |_, on_plan:, on_columns:, **_, &block|
      plan.each { |row| on_plan.call(row) }
      passes.each_with_index do |sample, pass|
        on_columns.call(fields, pass)
        sample.each { |row| block.call(row, pass) }
      end
      DataInvariants::Database::Source.new("private source", 1)
    end
  end

  def preview(**changes)
    described_class.call(**options.merge(changes))
  end

  it "reports only bounded observations and per-test pseudonyms without saving the draft" do
    original = rule.attributes
    report = preview
    expect(report).to include(status: :ok, classification: :read_only_select, schema: :valid, output: :valid,
      cursor: :not_configured, stable_order: :observed, rows: 1, bytes: rows.first.to_json.bytesize, truncated: false)
    expect(report[:duration_ms]).to be >= 0
    expect(report[:explain]).to include(full_scans: 1, index_scans: 0)
    expect(report[:warnings]).to include(:review_full_scan_filters, :check_indexes_on_filter_and_order_columns)
    expect(report[:samples].sole[:identity]).not_to eq(preview[:samples].sole[:identity])
    expect(report[:samples].sole[:evidence]).to eq([ "[redacted]" ])
    expect(report.to_json).not_to match(/private|accounts|SELECT/)
    expect(rule.reload.attributes).to eq(original)
    expect(rule.versions).to be_empty
  end

  it "checks the extra key for ties without including it in the preview budget" do
    options.merge!(sql: "SELECT id, note FROM accounts", pagination: { "columns" => [ "id" ], "page_size" => 1 })
    rows.first["id"] = 1
    rows << rows.first.merge("id" => 2)
    options[:settings].merge!(max_rows: 1, max_bytes: rows.first.to_json.bytesize)
    report = preview
    expect(report).to include(status: :ok, rows: 1, bytes: rows.first.to_json.bytesize, truncated: false)
    expect(report[:samples].size).to eq(1)
    expect(database).to have_received(:preview) { |_, binds:, **| expect(binds.last.value).to eq(2) }
    rows.last["id"] = 1
    expect(preview).to include(status: :invalid_output, output: :invalid)
  end

  it "tests a new draft against a saved target without creating a rule" do
    options
    draft = target.rules.build(name: "Draft")
    expect { expect(preview(rule: draft)[:status]).to eq(:ok) }.not_to change(DataInvariants::Rule, :count)
    expect(draft.evidence_columns).to eq([])
  end

  it "rejects hostile SQL and invalid settings before planning" do
    expect(database).not_to receive(:preview)
    [ "SELECT 1; DELETE FROM accounts", "WITH x AS (DELETE FROM accounts) SELECT 1",
      "SELECT pg_sleep(1)", "EXPLAIN ANALYZE SELECT 1", "SELECT 1 INTO OUTFILE 'private'" ].each do |sql|
      expect(preview(sql: sql)).to include(status: :rejected, classification: :rejected)
    end
    expect(preview(settings: { enabled: true })[:status]).to eq(:invalid_definition)
    expect(preview(cursor: {})[:cursor]).to eq(:invalid)
  end

  it "rejects missing budgets on new drafts before planning" do
    expect(database).not_to receive(:preview)
    %i[timeout_ms max_rows max_bytes].each do |budget|
      draft = target.rules.build(name: "Draft", budget => nil)
      expect(preview(rule: draft)).to include(status: :invalid_definition, classification: :unchecked)
    end
  end

  it "reports unsupported targets without opening a connection" do
    local = DataInvariants::Target.create!(name: "Local", adapter: "syrus")
    expect(preview(rule: local.rules.create!(name: "Local"), adapter: "syrus"))
      .to include(status: :unsupported_adapter, warnings: [ :use_mysql_or_postgresql ])
  end

  it "validates metadata for empty results and rejects duplicate aliases" do
    rows.clear
    expect(preview).to include(status: :ok, schema: :valid, rows: 0, samples: [])
    fields << "id"
    expect(preview).to include(status: :invalid_schema, schema: :invalid)
  end

  it "checks unique identities and compares the ordered sequences" do
    rows << rows.first.dup
    expect(preview[:status]).to eq(:invalid_output)
    rows.last["id"] = "second"
    passes[1] = rows.reverse
    expect(preview).to include(status: :unstable_order, stable_order: :unstable)
  end

  it "does not mistake an inner sort or a literal for a deterministic outer order" do
    sql = "SELECT id, 'ORDER BY id' AS note FROM (SELECT id FROM accounts ORDER BY id) t"
    expect(preview(sql: sql)[:warnings]).to include(:order_by_unique_key)
    expect(preview(sql: options[:sql] + " + 1")[:warnings]).to include(:order_by_unique_key)
  end

  it "validates cursor types and strict advancement without disclosing or changing the lower bound" do
    cursor = { "columns" => [ "id" ], "parameters" => [ "after_id" ] }
    parameters = [ { "name" => "after_id", "type" => "integer", "value" => 8 } ]
    query = { cursor: cursor, parameters: parameters, sql: "SELECT id, note FROM accounts WHERE id > ? ORDER BY id" }
    rows.first["id"] = 8
    expect(preview(**query)).to include(status: :invalid_cursor, cursor: :invalid)
    rows.first["id"] = 9
    expect(preview(**query)).to include(status: :ok, cursor: :valid)
    expect(parameters.first["value"]).to eq(8)
  end

  it "enforces stricter draft budgets and independent hard caps even for large rule limits" do
    rows.replace(101.times.map { |id| { "id" => id, "note" => "ä" } })
    settings = { evidence_columns: [ "note" ], timeout_ms: 60_000, max_rows: 1000, max_bytes: 1.megabyte }
    report = preview(settings: settings)
    expect(report).to include(status: :truncated, truncated: true, rows: 100)
    expect(report[:samples].size).to eq(5)
    expect(database).to have_received(:preview).with(options[:sql], hash_including(timeout_ms: 5000))
    expect(preview(settings: settings.merge(max_rows: 1))[:rows]).to eq(1)
    expect(preview(settings: settings.merge(max_bytes: rows.first.to_json.bytesize - 1)))
      .to include(status: :truncated, bytes: 0, rows: 0)
    rows.first["note"] = "a" * 65_536
    expect(preview(settings: settings)).to include(status: :truncated, bytes: 0, rows: 0)
  end

  it "reports unsupported driver features without exposing diagnostics" do
    allow(database).to receive(:preview).and_raise(DataInvariants::Database::Unsupported, "private diagnostic")
    report = preview
    expect(report).to include(status: :unsupported_feature, warnings: [ :check_adapter_version_and_query_features ])
    expect(report.to_json).not_to include("private")
  end

  it "bounds plan output and warns on unknown formats" do
    plan.replace([ { "plan" => "private" } ])
    expect(preview[:warnings]).to include(:check_adapter_explain_support)
    plan.first["plan"] *= 10_000
    expect(preview).to include(status: :truncated, truncated: true, rows: 0)
  end

  it "summarizes nested PostgreSQL scans without returning plan text" do
    plan.replace([ "  ->  Parallel Seq Scan on private (cost=1)", "Index Only Scan using private (cost=2)" ]
      .map { |line| { "QUERY PLAN" => line } })
    expect(preview[:explain]).to include(full_scans: 1, index_scans: 1)
  end
end
