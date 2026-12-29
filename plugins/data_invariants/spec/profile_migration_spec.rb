require "rails_helper"
require_relative "../db/migrate/20261229174216_bind_data_invariants_targets_to_profiles"

RSpec.describe DataInvariants::ProfileMigration do
  let(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user:) }
  let(:migration) { described_class.new(user:) }
  let(:profile) do
    Syrus::Host::MysqlConnection.create!(label: "Reports", host: "db.example.org",
      username: "reader", port: 3306, default_database: "reports")
  end
  let(:credential) { MysqlDbBrowser::CredentialMaterial.store!(profile, "secret", user:) }
  let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "mysql", credential_id: credential.id) }

  before do
    %w[credential_store data_invariants mysql_db_browser].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
    target
  end

  it "upgrades and rolls back the schema repeatedly without replacing legacy records" do
    ddl = BindDataInvariantsTargetsToProfiles.new
    ddl.suppress_messages do
      2.times { ddl.down }
      2.times { ddl.up }
    end
    expect(target.reload).to have_attributes(credential_id: credential.id, connection_id: nil)
  end

  it "leaves local targets, immutable provenance, cursors, waivers and Job links untouched" do
    local = DataInvariants::Target.create!(adapter: "syrus", name: "Syrus")
    rule = target.rules.create!(name: "Owners")
    fingerprint = Digest::SHA256.hexdigest(JSON.generate([ "db.example.org", 3306, "reports", "reader" ]))
    version = rule.versions.build(number: 1, sql: "SELECT id FROM orders", evaluation: {
      identity_generation: 1, target_id: target.id, credential_id: credential.id, adapter: "mysql", source_fingerprint: fingerprint
    })
    version.save!(validate: false)
    rule.update_columns(active_version_id: version.id, enabled: true)
    check = rule.checks.create!(target:, rule_version: version, trigger_kind: "manual", state: "completed",
      scheduled_at: Time.current, cursor_upper: [ 42 ])
    episode = rule.violations.create!(target:, fingerprint: "digest", identity_values: "private",
      identity_generation: 1, first_detected_at: Time.current, last_detected_at: Time.current, detection_count: 1, current_evidence: {})
    episode.waive!(reason: "Reviewed")
    link = episode.job_links.build(job_id: 12, instructions: { "reason" => "Investigate" })
    link.save!(context: :link)
    records = [ local, rule, version, check, episode, link ]
    before = records.map { |record| record.reload.attributes }
    expect(migration.call.sole).to include(status: "would_bind", connection_ids: [ profile.id ])
    expect(target.reload.connection_id).to be_nil
    2.times { expect(migration.call(apply: true).sole).to include(status: "bound", reset_required: false) }
    expect(target.reload.connection_id).to eq(profile.id)
    expect(migration.call(apply: true, rollback: true, mappings: { target.id => [ profile.id ] }).sole[:status]).to eq("unbound")
    expect(target.reload).to have_attributes(connection_id: nil, credential_id: credential.id)
    expect(records.map { |record| record.reload.attributes }).to eq(before)
  end

  it "checks the latest and active snapshots together without reading every profile or querying per rule" do
    source = { target_id: target.id, credential_id: credential.id, adapter: "mysql",
      source_fingerprint: Digest::SHA256.hexdigest(JSON.generate([ profile.host, profile.port, profile.default_database, profile.username ])) }
    3.times do |index|
      rule = target.rules.create!(name: "Orders #{index}")
      active = rule.versions.build(number: 1, sql: "SELECT id FROM orders",
        evaluation: index.zero? ? source.merge(source_fingerprint: "old") : source)
      active.save!(validate: false)
      rule.update_columns(active_version_id: active.id)
      rule.versions.build(number: 2, sql: active.sql, evaluation: source).save!(validate: false)
    end
    expect(Syrus::Host::DatabaseProfiles).to receive(:list).once.with(context: anything,
      engine: "mysql", credential_ids: [ credential.id ]).and_call_original
    queries = []
    capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/FROM ["`]?data_invariants_rule_versions/i) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      expect(migration.call.sole[:status]).to eq("reset_required")
    end
    expect(queries.size).to eq(1)
  end

  it "batches preview lookups across targets and rechecks access on apply" do
    others = 3.times.map do |index|
      DataInvariants::Target.create!(name: "Other #{index}", adapter: "mysql", credential_id: credential.id)
    end
    rule = others.last.rules.create!(name: "Orders")
    rule.versions.build(number: 1, sql: "SELECT id FROM orders", evaluation: { source_fingerprint: "old" }).save!(validate: false)
    queries = []
    capture = ->(*args) { queries << args.last[:sql] }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
      expect(migration.call.pluck(:status)).to eq(%w[would_bind would_bind would_bind reset_required])
    end
    expect(queries.grep(/FROM ["`]?mysql_connections\b/i).size).to eq(2)
    expect(queries.grep(/FROM ["`]?credential_store_credentials\b/i).size).to eq(2)
    expect(queries.grep(/FROM ["`]?data_invariants_rule_versions\b/i).size).to eq(1)

    credential.update!(allowed_tools: [ "mysql_db_browser_execute_query" ])
    expect(migration.call(apply: true).pluck(:status).uniq).to eq([ "unavailable" ])
    expect(DataInvariants::Target.where.not(connection_id: nil)).to be_empty
  end

  it "requires an explicit eligible ID for duplicate candidates and never falls back after deletion" do
    other = profile.dup
    other.save!
    expect(migration.call(apply: true).sole[:status]).to eq("ambiguous")
    expect(Mysql2::Client).not_to receive(:new)
    expect { target.reload.database(context:).server_time }.to raise_error(DataInvariants::Database::Unavailable)
    expect(migration.call(apply: true, mappings: { target.id => [ other.id ] }).sole[:status]).to eq("bound")
    expect(target.reload.connection_id).to eq(other.id)
    other.destroy!
    expect(migration.call(apply: true).sole[:status]).to eq("missing")
    expect { target.reload.database(context:).server_time }.to raise_error(DataInvariants::Database::Unavailable)
  end

  it "rejects an unrelated credential and stale rollback instructions" do
    other = profile.dup
    other.update!(credential_store_credential_id: nil)
    mapping = { target.id => [ other.id ] }
    expect(migration.call(apply: true, mappings: mapping).sole[:status]).to eq("missing")
    expect(target.reload.connection_id).to be_nil
    migration.call(apply: true)
    expect(migration.call(apply: true, mappings: mapping, rollback: true).sole[:status]).to eq("binding_changed")
    expect(target.reload.connection_id).to eq(profile.id)
  end

  it "checks the generated profile rules against mismatched engines, handles and orphans" do
    queries = JSON.parse(Rails.root.join("db/invariant_candidates/sqlite.json").read).fetch("rules")
      .select { |entry| entry.fetch("id").match?(/\Adata_invariants_targets_(binding|orphan)_/) }
    expect(queries.size).to eq(4)
    violations = lambda do
      queries.flat_map { |entry| DataInvariants::Target.connection.select_values(entry.fetch("sql")) }.uniq
    end
    expect(violations.call).to eq([ target.id ])
    migration.call(apply: true)
    expect(violations.call).to be_empty
    target.update_columns(adapter: "postgresql")
    expect(violations.call).to eq([ target.id ])
    target.update_columns(adapter: "mysql", replica_credential_id: credential.id + 1, replica_connection_id: profile.id)
    expect(violations.call).to eq([ target.id ])
    target.update_columns(replica_credential_id: credential.id)
    expect(violations.call).to be_empty
    profile.destroy!
    expect(violations.call).to eq([ target.id ])
  end

  it "cannot partially bind a replica pair or silently use its primary" do
    missing = CredentialStore::Credential.create!(name: "Missing", credential_type: "mysql_db_browser.connection",
      scope_type: "instance", created_by: user, payload: "secret")
    target.update!(replica_credential_id: missing.id)
    expect(migration.call(apply: true).sole[:status]).to eq("missing")
    expect(target.reload.connection_id).to be_nil
    expect(Mysql2::Client).not_to receive(:new)
    expect { target.database(context:).server_time }.to raise_error(DataInvariants::Database::Unavailable)
  end

  context "with an existing PostgreSQL login" do
    let(:credential) do
      CredentialStore::Credential.create!(name: "Orders", credential_type: "data_invariants.postgresql",
        scope_type: "user", scope_id: user.id, created_by: user, safe_metadata: { host: "db.example.org" },
        target_constraints: { allowed_hosts: [ "db.example.org" ] }, allowed_tools: [ "data_invariants" ],
        payload: { database: "reports", username: "reader", password: "private-login" }.to_json)
    end
    let(:target) { DataInvariants::Target.create!(name: "Reports", adapter: "postgresql", credential_id: credential.id) }

    it "allows explicit creation for a changed source but rejects the old scan before dispatch" do
      rule = target.rules.create!(name: "Orders")
      old = rule.versions.build(number: 1, sql: "SELECT id FROM orders", evaluation: {
        target_id: target.id, adapter: target.adapter, credential_id: credential.id, source_fingerprint: "old"
      })
      old.save!(validate: false)
      rule.update_columns(active_version_id: old.id)
      expect(migration.call(apply: true).sole).to include(status: "reset_required", connection_ids: [ "create" ])
      mapping = { target.id => [ "create" ] }
      expect(migration.call(mappings: mapping).sole).to include(status: "would_bind", reset_required: true)
      expect(DatabaseProfile.count).to eq(0)
      result = migration.call(mappings: mapping, apply: true).sole
      expect(result).to include(status: "bound", reset_required: true, connection_ids: [ target.reload.connection_id ])
      expect(old.reload.evaluation.fetch("source_fingerprint")).to eq("old")

      database = target.database(context:)
      credential.update!(allowed_tools: %w[data_invariants database.scheduled_read])
      definition = double(query_sql: old.sql, query_binds: [], evaluation: { "timeout_ms" => 5000 })
      pages = double(definition:, columns!: nil, fingerprint: old.evaluation.fetch("source_fingerprint"),
        budget: DataInvariants::RuntimeBudget.new(target))
      client = double("PostgreSQL", set_notice_processor: nil)
      expect(PG).to receive(:connect).and_yield(client)
      expect(client).not_to receive(:send_query)
      expect { database.scan(pages) }.to raise_error(DataInvariants::Database::Rejected)
    end

    it "selects an ambiguous primary and creates its replica atomically" do
      replica = credential.dup
      replica.update!(name: "Replica", payload: credential.payload)
      target.update!(replica_credential_id: replica.id)
      primary = DatabaseProfile.create!(label: "Primary", engine: "postgresql", host: "db.example.org",
        port: 5432, username: "reader", default_database: "reports", default_schema: "public",
        tls_mode: "verify_full", credential_store_credential_id: credential.id)
      primary.dup.update!(label: "Duplicate")
      expect(migration.call(apply: true).sole[:status]).to eq("ambiguous")
      stale = { target.id => [ "create", "create" ] }
      expect(migration.call(mappings: stale, apply: true).sole[:status]).to eq("binding_changed")
      mapping = { target.id => [ primary.id, "create" ] }
      expect(migration.call(mappings: mapping).sole[:connection_ids]).to eq(mapping[target.id])
      expect { migration.call(mappings: mapping, apply: true) }.to change(DatabaseProfile, :count).by(1)
      expect(target.reload.connection_id).to eq(primary.id)
      expect(DatabaseProfile.find(target.replica_connection_id).credential_store_credential_id).to eq(replica.id)
      expect(migration.call(apply: true).sole[:status]).to eq("bound")
    end

    it "creates only a public-schema, verified profile with the original scoped reference" do
      original = credential.reload.attributes
      expect { expect(migration.call.sole[:connection_ids]).to eq([ "create" ]) }.not_to change(DatabaseProfile, :count)
      expect { 2.times { migration.call(apply: true) } }.to change(DatabaseProfile, :count).by(1)
      saved = DatabaseProfile.find(target.reload.connection_id)
      expect(saved).to have_attributes(engine: "postgresql", default_database: "reports", username: "reader",
        default_schema: "public", search_path: [ "public" ], tls_mode: "verify_full", port: 5432,
        credential_store_credential_id: credential.id, agentic_access_enabled: false, allow_writes: false)
      expect(credential.reload.attributes).to eq(original)
      expect([ saved.attributes, migration.call ].to_json).not_to include("private-login")
      saved.update!(default_database: "different")
      expect(PG).not_to receive(:connect)
      expect { target.database(context:).server_time }.to raise_error(DataInvariants::Database::Unavailable)
    end

    it "refuses inaccessible or malformed credentials without creating a profile" do
      credential.update!(scope_id: Factories.user(admin: true).id)
      expect(migration.call(apply: true).sole[:status]).to eq("unavailable")
      credential.update!(scope_id: user.id, payload: "invalid")
      expect(migration.call(apply: true).sole[:status]).to eq("unavailable")
      expect(target.reload.connection_id).to be_nil
      expect(DatabaseProfile.count).to eq(0)
    end
  end
end
