require "rails_helper"
require "sqlite3"

RSpec.describe DataInvariants::RulePack, "plugin contributions" do
  roots = Rails.root.glob("plugins/*/config/invariant_packs")
  manifests = roots.to_h do |root|
    [ root.parent.parent.basename.to_s, JSON.parse(root.join("coverage.json").read) ]
  end

  # Keep the real hosted-point resolution and health checks. Change only
  # the installed manifest set, without running unrelated lifecycle hooks.
  let(:registry) { Syrus::Host::PluginRegistry }
  let(:installed) { registry.all_plugins.map { |plugin| plugin.with(enabled: true) } }

  before do
    allow(registry).to receive(:all_plugins).and_return(installed)
    PluginRecord.where(name: manifests.keys).update_all(enabled: true)
  end

  it "covers bundled schemas even when the original migrations predate plugin extraction" do
    owners = Rails.root.glob("plugins/*/db/migrate").map { |dir| dir.parent.parent.basename.to_s }
    expect(manifests.keys).to include(*owners)
    expect(registry.providers_with_owner_for("data_invariants:rule_pack").map(&:first)).to match_array(manifests.keys)
    inventory = JSON.parse(Rails.root.join("db/invariant_candidates/coverage.json").read)
    inventory.fetch("tables").each do |table, entry|
      next if %w[app_settings jobs runs].include?(table) # Plugins add columns to these host tables.

      migrations = entry.fetch("plugin_migrations").select { |path| Rails.root.join(path).file? }
      models = entry.fetch("models").flat_map do |name|
        Rails.root.glob("plugins/*/app/models/#{name.underscore}.rb").map do |file|
          file.relative_path_from(Rails.root).each_filename.to_a[1]
        end
      end
      candidates = migrations.map { |path| path.split("/")[1] } | models
      next if candidates.empty?

      covered = manifests.select { |_, m| m.fetch("tables").key?(table) }.keys
      expect(covered).not_to be_empty, table
      expect(covered - candidates).to be_empty, table
      expect(models - covered).to be_empty, table
    end
  end

  def search_coverage(manifests, providers)
    advertised = providers.flat_map do |owner, source|
      next [] unless source.respond_to?(:search_database_tables)

      source.search_database_tables.map { |table| [ owner, table, "search_#{owner}/v1/#{table}" ] }
    end
    released = manifests.flat_map do |owner, manifest|
      manifest.fetch("tables").filter_map do |table, ref|
        [ owner, table, ref ] if ref.start_with?("search_")
      end
    end
    [ released, advertised ]
  end

  it "matches search releases to all registered indexes and their owners in both directions" do
    released, advertised = search_coverage(manifests, registry.providers_with_owner_for("global_search:source"))
    expect(released).to match_array(advertised)
  end

  it "rejects an orphaned release after an owner's last search source disappears" do
    stale = { "example" => { "tables" => { "old_fts" => "search_example/v1/old_fts" } } }
    released, advertised = search_coverage(stale, [])
    expect(released - advertised).to eq([ %w[example old_fts search_example/v1/old_fts] ])
  end

  it "withdraws all contributions when the hosting plugin is disabled" do
    installed.map! { |plugin| plugin.name == "data_invariants" ? plugin.with(enabled: false) : plugin }
    expect(registry.providers_with_owner_for("data_invariants:rule_pack")).to be_empty
  end

  it "rejects a stale host manifest after persisted disablement" do
    ids = manifests.values.flat_map { |manifest| manifest.fetch("tables").values.map { |ref| ref.split("/").first } }.uniq
    expect(ids).to all(satisfy { |id| described_class.available?(id) })
    PluginRecord.find_by!(name: "data_invariants").update_column(:enabled, false)
    expect(ids.none? { |id| described_class.available?(id) }).to be(true)
  end

  def insert(db, table, row)
    columns = row.keys.map { |key| "`#{key}`" }.join(", ")
    db.execute("INSERT INTO `#{table}` (#{columns}) VALUES (#{Array.new(row.size, '?').join(', ')})", row.values)
  end

  def verify_fixture(table, rule, data, search:)
    SQLite3::Database.new(":memory:") do |db|
      sql = rule.fetch("sql")
      expect(sql).to start_with("SELECT x.#{search ? 'rowid' : 'id'} AS row_id FROM #{table} x ")
      if search
        db.execute("CREATE VIRTUAL TABLE #{table} USING fts5(body, #{table.delete_suffix('_fts')}_id UNINDEXED)")
        binds = []
      else
        # Copy types without constraints to exercise corrupt rows in isolation.
        sql.scan(/(?:FROM|JOIN) (\w+)/).flatten.uniq.each do |name|
          columns = ActiveRecord::Base.connection.columns(name).map { |column| "`#{column.name}` #{column.sql_type}" }
          db.execute("CREATE TABLE `#{name}` (#{columns.join(', ')})")
        end
        target = DataInvariants::Target.new(adapter: "mysql")
        query = DataInvariants::RuleDefinition.draft(target.rules.build, adapter: "mysql", **rule.except("id").symbolize_keys)
        sql = query.query_sql
        binds = query.query_binds.map(&:value)
      end
      data.fetch("related", {}).each { |name, row| insert(db, name, row) }
      key = search ? "rowid" : "id"
      insert(db, table, data.fetch("valid").merge(key => 101))
      expect(db.execute(sql, binds)).to be_empty
      [ data.fetch("invalid"), *data.fetch("additional_invalid", []) ].each do |row|
        insert(db, table, row.merge(key => 1))
        expect(db.execute(sql, binds)).to eq([ [ 1 ] ])
        db.execute("DELETE FROM #{table} WHERE #{key} = 1")
        expect(db.execute(sql, binds)).to be_empty
      end
    end
  end

  it "keeps installed versions, checks and violations readable while blocking new work after owner removal" do
    user = Factories.user(admin: true)
    context = Syrus::Host::ToolContext.new(surface: :admin, role: nil, user: user)
    target = DataInvariants::Target.create!(name: "Local", adapter: "syrus")
    # Exercise real installation and check persistence without a live reader.
    allow(DataInvariants::Database::LocalMysql).to receive(:dialect).and_return("mysql")
    allow(DataInvariants::Database::LocalMysql).to receive(:reader).and_return(nil)
    allow_any_instance_of(DataInvariants::Target).to receive(:credential_available?).and_return(true)
    database = target.database(context: context)
    allow(database).to receive_messages(source_current?: true, authorize_execution!: true)
    allow(DataInvariants::Database).to receive(:for).and_call_original
    allow(DataInvariants::Database).to receive(:for).with(target, any_args).and_return(database)
    source = DataInvariants::Database::Source.new("local", 1)
    %i[verify preview].each do |operation|
      allow(database).to receive(operation) do |_, on_columns:, **, &block|
        2.times do |pass|
          on_columns.call([ "row_id" ], pass)
          block.call({ "row_id" => 7 }, pass)
        end
        source
      end
    end
    disable_during_scan = nil
    allow(database).to receive(:scan) do |pages|
      pages.observe!("epoch" => "123456")
      pages.each do |_, pass|
        pages.columns!([ "row_id" ], pass)
        pages.add!("row_id" => 7)
        disable_during_scan&.update_column(:enabled, false)
      end
      source
    end
    # Prefer a separate contributor so the host stays available. The host
    # supplies its own pack even in an installation without optional plugins.
    owner = manifests.keys.find { |name| name != "data_invariants" && manifests[name]["tables"].values.any? { |ref| ref.start_with?("plugin_") } }
    owner ||= "data_invariants"
    pack = described_class.load("plugin_#{owner}", version: 1)
    version = pack.install!(target: target, context: context).first
    rule = version.rule
    activation = DataInvariants::RuleActivation.new(rule, context)
    activation.activate!(version_id: version.id, operation: "full_reset")
    completed = DataInvariants::Scheduler.manual!(rule, user: user)
    DataInvariants::CheckJob.perform_now(completed.id)
    expect(completed.reload.outcome).to eq("violations")
    interrupted = DataInvariants::Scheduler.manual!(rule, user: user)
    queued = DataInvariants::Scheduler.manual!(rule, user: user)

    # Another process disabled the contributor while this worker still
    # has the enabled manifest. Bypass local lifecycle callbacks.
    disable_during_scan = PluginRecord.find_by!(name: owner)
    DataInvariants::CheckJob.perform_now(interrupted.id)
    expect(interrupted.reload.state).to eq("disabled")
    expect(interrupted.pages_completed).to eq(0)
    expect(interrupted.occurrences).to be_empty
    expect(registry.providers_with_owner_for("data_invariants:rule_pack").map(&:first)).to include(owner)
    expect { described_class.load(pack.id, version: 1) }.to raise_error(described_class::Invalid)
    expect { pack.install!(target: target, context: context) }.to raise_error(described_class::Invalid)
    expect(version.reload.pack_available?).to be(false)
    expect(DataInvariants::Scheduler.manual!(rule, user: user).state).to eq("disabled")
    expect { DataInvariants::Scheduler.schedule_due! }.not_to change(DataInvariants::Check, :count)
    expect { activation.activate!(version_id: version.id, operation: "full_reset") }.to raise_error(DataInvariants::RuleActivation::Invalid)
    expect(database).not_to receive(:scan)
    DataInvariants::CheckJob.perform_now(queued.id)
    expect(queued.reload.state).to eq("disabled")
    installed.reject! { |plugin| plugin.name == owner }
    expect(completed.reload.rule_version.evaluation.fetch("pack")).to include("id" => pack.id, "checksum" => pack.checksum)
    expect(completed.rule_version.sql).to eq(version.sql)
    expect(completed.occurrences.sole.violation).to eq(rule.reload.violations.sole)
  end

  roots.each do |root|
    owner = root.parent.parent.basename.to_s
    releases = root.glob("*/v1.json")
    it "verifies #{owner} release checksums, coverage and clean, corrupt and repaired fixtures" do
      fixtures = JSON.parse(root.join("../../spec/fixtures/invariant_packs.json").read)
      links = {}
      releases.each do |file|
        id = file.parent.basename.to_s
        pack = described_class.load(id, version: 1)
        search = pack.adapter == "sqlite"
        expect { pack.install!(target: nil, context: nil) }.to raise_error(described_class::Incompatible) if search
        rules = search ? pack.search_rules : JSON.parse(file.read).fetch("rules")
        rules.each do |rule|
          table = rule.fetch("id")
          # Private joins must disappear with the same owner. Do not let a
          # healthy pack depend on a table from an unrelated installation.
          references = rule.fetch("sql").scan(/(?:FROM|JOIN) (\w+)/).flatten
          expect(references - fixtures.keys).to be_empty
          links[table] = "#{id}/v1/#{table}"
          verify_fixture(table, rule, fixtures.fetch(table), search: search)
        end
      end
      expect(links).not_to be_empty
      expect(manifests.fetch(owner)).to eq("format" => 1, "owner" => owner, "tables" => links)
      expect(fixtures.keys).to match_array(links.keys)
    end

    it "rejects disabled, unloaded and deleted #{owner} releases, including a previously loaded copy" do
      id = releases.first.parent.basename.to_s
      original = installed.dup
      pack = described_class.load(id, version: 1)
      installed.map! { |plugin| plugin.name == owner ? plugin.with(enabled: false) : plugin }
      expect { described_class.load(id, version: 1) }.to raise_error(described_class::Invalid)
      expect { pack.install!(target: nil, context: nil) }.to raise_error(described_class::Invalid)
      # Replacing a registered manifest advances the registry generation in production.
      installed.map! { |plugin| plugin.name == owner ? plugin.with(enabled: true, loaded: false) : plugin }
      registry.bump_generation!
      expect { described_class.load(id, version: 1) }.to raise_error(described_class::Invalid)
      expect { pack.install!(target: nil, context: nil) }.to raise_error(described_class::Invalid)
      installed.reject! { |plugin| plugin.name == owner }
      expect { described_class.load(id, version: 1) }.to raise_error(described_class::Invalid)
      installed.replace(original)
      registry.bump_generation!
      expect(described_class.load(id, version: 1).checksum).to eq(pack.checksum)
    end
  end
end
