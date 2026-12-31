require "rails_helper"
require "pg"

RSpec.describe DataInvariants::RulePack do
  let_it_be(:user) { Factories.user(admin: true) }
  let(:context) { Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user) }
  let_it_be(:target) { DataInvariants::Target.create!(name: "Local", adapter: "syrus") }
  let(:local) { DataInvariants::Database::LocalMysql }
  let(:primary) { { adapter: "mysql2", host: "db.example.org", database: "primary", username: "writer" } }
  let(:reader) do
    Syrus::Host::MysqlConnection.new(label: "Reader", host: "db.example.org", port: 3306,
      username: "reader", default_database: "primary", allow_writes: false).tap(&:save!)
  end
  let(:credential) { MysqlDbBrowser::CredentialMaterial.store!(reader, "reader-password", user: user) }
  let(:client) { instance_double(Mysql2::Client, query: nil, close: nil) }
  let(:pack) { described_class.load("syrus_smoke", version: 1) }
  let(:upgrade) { described_class.load("syrus_smoke", version: 2) }

  def install(release = pack)
    release.install!(target: target, context: context)
  end

  it "loads the bundled release without registering a target" do
    expect { expect(pack.adapter).to eq("mysql") }.not_to change(DataInvariants::Target, :count)
    expect(pack.checksum).to match(/\A[0-9a-f]{64}\z/)
    expect { described_class.load("../syrus_smoke", version: 1) }.to raise_error(described_class::Invalid)
    expect { described_class.load("missing", version: 1) }.to raise_error(described_class::Invalid)
  end

  it "rejects corrupt bytes, invalid definitions, duplicate keys and unstable identifiers" do
    original = File.read(File.join(described_class::ROOT, "syrus_smoke/v1.json"))
    Dir.mktmpdir do |dir|
      stub_const("DataInvariants::RulePack::ROOT", dir)
      FileUtils.mkdir_p(File.join(dir, "syrus_smoke"))
      path = File.join(dir, "syrus_smoke/v1.json")
      File.write(path, original + " ")
      File.write("#{path}.sha256", Digest::SHA256.hexdigest(original))
      expect { pack }.to raise_error(described_class::Invalid)
      manifest = JSON.parse(original)
      rule = manifest.fetch("rules").first
      [ original.sub('"format": 1', '"format": 1, "format": 1'), "{",
        *[ { format: 2 }, { version: 2 }, { adapter: "auto" }, { rules: [] },
          { rules: [ rule, rule ] }, { rules: [ rule.merge("id" => "Unsafe/name") ] },
          { rules: [ rule.merge("sql" => "DELETE FROM jobs") ] } ].map { |changes| manifest.merge(changes.stringify_keys).to_json }
      ].each do |bytes|
        File.write(path, bytes)
        File.write("#{path}.sha256", Digest::SHA256.hexdigest(bytes))
        expect { described_class.load("syrus_smoke", version: 1) }.to raise_error(described_class::Invalid)
      end
    end
  end

  context "with a configured local reader" do
    before do
      stub_const("DataInvariants::RulePack::ROOT", File.expand_path("fixtures/rule_packs", __dir__))
      %w[credential_store data_invariants mysql_db_browser].each { |name| PluginRecord.find_by!(name: name).update!(enabled: true) }
      allow(local).to receive(:primary).and_return(primary)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("SYRUS_INVARIANTS_READER_CREDENTIAL_ID").and_return(credential.id.to_s)
      rows = instance_double(Mysql2::Result, fields: [ "id" ])
      allow(rows).to receive(:each).and_yield({ "id" => 1 })
      statement = instance_double(Mysql2::Statement, execute: rows, close: nil)
      allow(client).to receive(:prepare).and_return(statement)
      allow(Mysql2::Client).to receive(:new).with(hash_including(host: "db.example.org", port: 3306,
        database: "primary", username: "reader", password: "reader-password", local_infile: false)).and_return(client)
    end

    it "uses a separate read-only transaction, stages once and upgrades in place without scheduling" do
      first = install.sole
      expect(client).to have_received(:query).with("START TRANSACTION READ ONLY")
      expect(client).to have_received(:query).with("ROLLBACK")
      expect(client).to have_received(:close)
      expect(first.evaluation.fetch("pack")).to include("version" => 1, "checksum" => pack.checksum)
      leases = credential.access_events.where(action: "lease")
      initial_leases = leases.count
      expect(install).to eq([ first ])
      expect(leases.count).to eq(initial_leases)
      # The two verification passes share one prepared statement and reinstall does no remote work.
      expect(client).to have_received(:prepare).once
      second, added = install(upgrade)
      expect(second.rule_id).to eq(first.rule_id)
      expect(second.number).to eq(2)
      expect(second.evaluation["max_rows"]).to eq(DataInvariants::Rule.new.max_rows)
      expect(second.evaluation["identity_generation"]).to eq(1)
      expect(first.reload.sql).to include("id < 0")
      expect(added.number).to eq(1)
      expect(target.rules.pluck(:enabled, :active_version_id).uniq).to eq([ [ false, nil ] ])
      expect { install }.to raise_error(described_class::Conflict)
    end

    it "batches latest-version reads as a reinstalled release grows" do
      measurements = [ pack, upgrade ].map do |release|
        versions = install(release)
        queries = []
        capture = lambda do |*, payload|
          queries << payload[:sql] if payload[:sql].match?(/SELECT .*FROM .*data_invariants_rule_versions/i)
        end
        ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
          expect(install(release)).to match_array(versions)
        end
        expect(queries).not_to be_empty
        [ versions.size, queries.size ]
      end
      (small, baseline), (large, reads) = measurements
      expect(large).to be > small
      expect(reads).to be <= baseline
    end

    it "locks existing rules before the target and detects a publisher that won the rule lock" do
      first = install.sole
      # SQLite omits FOR UPDATE. Observe the locking scope and simulate a
      # competing publication completing just before the upgrade gets its rows.
      locking = DataInvariants::Rule.lock
      ordered = locking.order(:id)
      allow(DataInvariants::Rule).to receive(:lock).and_return(locking)
      allow(locking).to receive(:order).and_call_original
      allow(locking).to receive(:order).with(:id).and_return(ordered)
      acquired = false
      allow(ordered).to receive(:find).and_call_original
      allow(ordered).to receive(:find).with([ first.rule_id ]).and_wrap_original do |find, ids|
        DataInvariants::RuleVersions.publish!(rule: first.rule, context: context, expected_number: 1,
          adapter: "syrus", sql: first.sql, identity_columns: [ "id" ])
        find.call(ids).tap { acquired = true }
      end
      allow_any_instance_of(DataInvariants::Target).to receive(:lock!).and_wrap_original do |lock|
        expect(acquired).to be(true)
        lock.call
      end

      expect { install(upgrade) }.to raise_error(described_class::Conflict)
    end

    it "retests through the local reader on activation and leaves active versions pinned during upgrades" do
      first = install.sole
      rule = first.rule
      DataInvariants::RuleActivation.new(rule, context).activate!(version_id: first.id, operation: "full_reset")
      expect(client).to have_received(:prepare).with("EXPLAIN #{first.sql}")
      install(upgrade)
      expect(rule.reload).to be_enabled
      expect(rule.active_version).to eq(first)
      expect(rule.current_version.number).to eq(2)
    end

    it "rejects an incompatible external dialect before connecting" do
      other = DataInvariants::Target.create!(name: "Other", adapter: "postgresql", credential_id: credential.id)
      expect(PG).not_to receive(:connect)
      expect(Mysql2::Client).not_to receive(:new)
      expect { pack.install!(target: other, context: context) }.to raise_error(described_class::Incompatible)
    end

    it "rolls back earlier writes if the final source check fails" do
      connection = reader
      target_id = target.id
      drift = ->(version) { connection.update!(allow_writes: true) if version.rule.target_id == target_id }
      DataInvariants::RuleVersion.after_create(drift)
      expect { install(upgrade) }.to raise_error(DataInvariants::RuleVersions::Stale)
      expect(connection.allow_writes).to be(true)
      expect(target.rules.reload).to be_empty
    ensure
      DataInvariants::RuleVersion.skip_callback(:create, :after, drift)
    end

    it "rejects changed release bytes under the same version" do
      install
      Dir.mktmpdir do |dir|
        path = File.join(dir, "syrus_smoke/v1.json")
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, File.read(File.join(described_class::ROOT, "syrus_smoke/v1.json")) + " ")
        File.write("#{path}.sha256", Digest::SHA256.file(path).hexdigest)
        stub_const("DataInvariants::RulePack::ROOT", dir)
        edited = described_class.load("syrus_smoke", version: 1)
        expect { install(edited) }.to raise_error(described_class::Conflict)
      end
    end

    it "rejects independent rules and intervening publications" do
      collision = target.rules.create!(name: "syrus_smoke/invalid_job_id")
      expect { install }.to raise_error(described_class::Conflict)
      collision.destroy!
      first = install.sole
      DataInvariants::RuleVersions.publish!(rule: first.rule, context: context, expected_number: 1,
        adapter: "syrus", sql: first.sql, identity_columns: [ "id" ])
      expect { install(upgrade) }.to raise_error(described_class::Conflict)
    end

    it "fails closed on unsupported primaries, missing readers and endpoint or privilege drift" do
      expect(Mysql2::Client).not_to receive(:new)
      primary[:adapter] = "sqlite3"
      expect { install }.to raise_error(described_class::Incompatible)
      primary[:adapter] = "mysql2"
      [ { host: "other.example.org" }, { port: 3307 }, { database: "other" }, { username: "reader" } ].each do |changes|
        allow(local).to receive(:primary).and_return(primary.merge(changes))
        expect { install }.to raise_error(DataInvariants::Database::Unavailable)
      end
      allow(local).to receive(:primary).and_return(primary)
      reader.update!(allow_writes: true)
      expect { install }.to raise_error(DataInvariants::Database::Unavailable)
      allow(ENV).to receive(:[]).with("SYRUS_INVARIANTS_READER_CREDENTIAL_ID").and_return(nil)
      expect { install }.to raise_error(DataInvariants::Database::Rejected)
      expect(target.rules).to be_empty
    end
  end
end
