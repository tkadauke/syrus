require "rails_helper"

RSpec.describe DataInvariants::RuleVersions do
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
    { rule: rule, context: context, expected_number: 0, adapter: "mysql", sql: "SELECT id, note FROM accounts",
      identity_columns: [ "id" ], settings: { evidence_columns: [ "note" ], timeout_ms: 100, max_rows: 2, max_bytes: 256 } }
  end
  let(:source) { DataInvariants::Database::Source.new("reports", 1) }
  let(:fields) { %w[id note] }
  let(:rows) { [ { "id" => 1, "note" => "private evidence" } ] }
  let(:passes) { [ rows, rows ] }

  before do
    adapter = database
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, context: context).and_return(adapter)
    allow(database).to receive(:source_current?).with(source).and_return(true)
    allow(database).to receive(:verify) do |_, on_columns:, **_, &block|
      sample_rows(on_columns, &block)
    end
  end

  def sample_rows(on_columns)
    passes.each_with_index do |sample, pass|
      on_columns.call(fields, pass)
      sample.each { |row| yield row, pass }
    end
    source
  end

  def publish(**changes)
    described_class.publish!(**options.merge(changes))
  end

  it "appends exact settings and SQL, retaining the previous snapshot and identity generation" do
    first = publish
    original = first.reload.attributes
    expect(first.evaluation).to include("adapter" => "mysql", "target_id" => target.id, "author_id" => user.id,
      "identity_generation" => 1, "identity_reset" => false, "identity_columns" => [ "id" ],
      "evidence_columns" => [ "note" ], "max_rows" => 2, "timeout_ms" => 100, "max_bytes" => 256)
    expect(first.evaluation.to_json).not_to include("private")
    second = publish(expected_number: 1, confirm_same_identity: true, sql: "SELECT id, note FROM accounts WHERE id > 0",
      settings: { max_rows: 5 }, consistency: "snapshot")
    expect(rule.reload.current_version).to eq(second)
    expect(second.reload.evaluation).to include("max_rows" => 5, "consistency" => "snapshot", "identity_generation" => 1)
    expect(rule.max_rows).to eq(5)
    expect(first.reload.attributes).to eq(original)
    expect { first.update!(sql: "SELECT 2") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    expect { rule.update!(max_rows: 6) }.to raise_error(ActiveRecord::RecordInvalid)
    expect { rule.versions.create!(number: 3, sql: first.sql, evaluation: first.evaluation) }
      .to raise_error(ActiveRecord::RecordInvalid)
  end

  it "requires an explicit decision for a different identity expression with the same alias and type" do
    publish(sql: "SELECT account_id AS id, note FROM accounts")
    edit = options.merge(expected_number: 1, sql: "SELECT owner_id AS id, note FROM accounts")
    expect { described_class.publish!(**edit) }.to raise_error(described_class::ResetRequired)
    expect { described_class.publish!(**edit, confirm_same_identity: "false") }.to raise_error(described_class::ResetRequired)
    replacement = described_class.reset_identity!(**edit)
    expect(replacement.evaluation).to include("identity_generation" => 2, "identity_confirmed" => false)
  end

  it "records confirmation for changes to parameters that may affect identity" do
    query = { sql: "SELECT id + ? AS id, note FROM accounts",
      parameters: [ { "name" => "delta", "type" => "integer", "value" => 1 } ] }
    publish(**query)
    query[:parameters].first["value"] = 2
    expect { publish(expected_number: 1, **query) }.to raise_error(described_class::ResetRequired)
    version = publish(expected_number: 1, confirm_same_identity: true, **query)
    expect(version.reload.evaluation).to include("identity_generation" => 1, "identity_confirmed" => true)
  end

  it "checks aliases even for no violations" do
    rows.clear
    [ %w[id], %w[id note note], %w[id note extra], %w[ID note] ].each do |aliases|
      fields.replace(aliases)
      expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    end
    fields.replace(%w[note id])
    expect(publish.number).to eq(1)
  end

  it "rejects missing, unstable, repeated or mixed-type identity values and overruns atomically" do
    [ nil, "", "  ", 1.1, [], {} ].each do |value|
      rows.first["id"] = value
      expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    end
    rows.first["id"] = 1
    passes[1] = [ rows.first.merge("id" => 2) ]
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    passes[1] = rows
    rows << rows.first.dup
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    rows.last["id"] = "2"
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    rows.last["id"] = 2
    rows << rows.first.merge("id" => 3)
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    rows.replace([ { "id" => 1, "note" => "ä" * 150 } ])
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    expect(rule.reload.versions).to be_empty
    expect(rule.evidence_columns).to be_empty
  end

  it "requires an explicit reset and rejects stale editors" do
    first = publish
    changes = { expected_number: 1, identity_columns: [ "note" ], settings: { evidence_columns: [ "id" ] } }
    expect { publish(**changes) }.to raise_error(described_class::ResetRequired)
    second = described_class.reset_identity!(**options.merge(changes))
    expect(second.reload.evaluation).to include("identity_generation" => 2, "identity_reset" => true)
    expect { publish(**changes) }.to raise_error(described_class::Stale)
    expect(first.reload.evaluation["identity_columns"]).to eq([ "id" ])
  end

  it "carries observed identity types through empty samples until an explicit reset" do
    publish
    rows.clear
    expect(publish(expected_number: 1).evaluation["identity_types"]).to eq([ "Integer" ])
    rows << { "id" => "1", "note" => nil }
    expect { publish(expected_number: 2) }.to raise_error(described_class::ResetRequired)
    version = described_class.reset_identity!(**options.merge(expected_number: 2))
    expect(version.evaluation).to include("identity_generation" => 3, "identity_types" => [ "String" ])
  end

  it "fails closed on absent driver metadata or an interrupted verification" do
    passes.clear
    expect { publish }.to raise_error(DataInvariants::RuleSample::Invalid)
    allow(database).to receive(:verify).and_raise(DataInvariants::Database::Unavailable)
    expect { publish }.to raise_error(DataInvariants::Database::Unavailable)
    expect(rule.reload.current_version).to be_nil
  end

  it "rechecks settings under lock after the sample" do
    allow(database).to receive(:verify) do |_, on_columns:, **|
      2.times { |pass| on_columns.call(fields, pass) }
      rule.update!(max_bytes: 123)
      source
    end
    expect { publish }.to raise_error(described_class::Stale)
    expect(rule.reload.versions).to be_empty
    expect(rule.max_bytes).to eq(123)
  end

  it "rejects malformed contracts before requesting a sample" do
    expect(database).not_to receive(:verify)
    [ { adapter: "postgresql" }, { sql: "DELETE FROM accounts" }, { sql: "SELECT ?" },
      { identity_columns: [] }, { identity_columns: %w[id id] }, { identity_columns: [ "note" ] },
      { consistency: "unknown" }, { settings: { max_rows: 0 } }, { settings: { timeout_ms: 60_001 } },
      { settings: { max_rows: 1.2 } }, { settings: { max_bytes: -2 } }, { settings: { enabled: true } }, { pagination: {} },
      { cursor: { "columns" => [ "id" ], "parameters" => [ "missing" ] } },
      { parameters: [ { "name" => "n", "type" => "integer", "value" => "1" } ] } ].each do |changes|
      expect { publish(**changes) }.to raise_error(DataInvariants::Database::Rejected)
    end
  end

  {
    fixed: { sql: "SELECT id, note FROM accounts WHERE note > ?",
      parameters: [ { "name" => "start", "type" => "integer", "value" => 0 } ],
      cursor: { "columns" => [ "note" ], "parameters" => [ "start" ] } },
    incremental: { cursor: { "strategy" => "append_only", "columns" => [ "note" ] } }
  }.each do |mode, query|
    it "rejects evidence in #{mode} cursors before sampling or running a saved definition" do
      rows.first["note"] = 42
      version = publish(**query, settings: { evidence_columns: [] })
      # Simulate a snapshot published when cursor columns could also be evidence.
      version.evaluation["evidence_columns"] = [ "note" ]
      expect { DataInvariants::RuleDefinition.published(version) }.to raise_error(DataInvariants::RuleDefinition::InvalidCursor)

      expect(database).not_to receive(:verify)
      expect { publish(**query, expected_number: 1) }.to raise_error(DataInvariants::RuleDefinition::InvalidCursor)
    end
  end

  it "binds ordered parameters, enforces ascending cursors and retains precise parameter values" do
    parameters = [ [ "after_id", "integer", 0 ], [ "minimum", "decimal", "1.200" ],
      [ "start", "timestamp", "2026-10-01T12:15:32.123456Z" ] ]
      .map { |name, type, value| { "name" => name, "type" => type, "value" => value } }
    query = { sql: "SELECT id, note FROM accounts WHERE id > ? AND amount > ? AND created_at > ?",
      parameters: parameters, pagination: { "columns" => [ "id" ], "page_size" => 2 },
      cursor: { "columns" => [ "id" ], "parameters" => [ "after_id" ] } }
    samples = []
    allow(database).to receive(:verify) do |sql, binds:, timeout_ms:, on_columns:, **, &block|
      samples << rows.first.fetch("id")
      expect(sql).to include(query[:sql])
      expect(sql).to match(/ORDER BY (?:\w+\.)?id(?: ASC)? LIMIT \?/i)
      expect(timeout_ms).to eq(100)
      expect(binds.map(&:value)).to eq([ 0, BigDecimal("1.2"), Time.iso8601("2026-10-01T12:15:32.123456Z"), 1, nil, 3 ])
      sample_rows(on_columns, &block)
    end
    rows.first["id"] = 0
    expect { publish(**query) }.to raise_error(DataInvariants::RuleSample::Invalid)
    rows.first["id"] = 1
    version = publish(**query)
    expect(version.reload.evaluation).to include(query.except(:sql).stringify_keys)
    expect(samples).to include(0, 1)
  end
end
