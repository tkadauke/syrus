require "rails_helper"
require "sqlite3"
require_relative "../config/rule_packs/syrus_operational/v1"

RSpec.describe "Bundled invariant releases" do
  let(:root) { Pathname(DataInvariants::RulePack::ROOT) }
  let(:tables) { read_json(Rails.root.join("db/invariant_candidates/coverage.json")).fetch("tables") }

  def read_json(file)
    JSON.parse(file.read, allow_duplicate_key: false)
  end

  def releases(directory)
    files = directory.glob("**/*.json") - [ directory.join("coverage.json") ]
    expect(directory.glob("**/*.sha256").map(&:to_s)).to match_array(files.map { |file| "#{file}.sha256" })
    files.flat_map do |file|
      pack = read_json(file)
      prefix = "#{pack.fetch('id')}/v#{pack.fetch('version')}"
      expect(file).to eq(directory.join("#{prefix}.json"))
      expect(File.read("#{file}.sha256").strip).to eq(Digest::SHA256.file(file).hexdigest)
      expect(pack.fetch("rules")).not_to be_empty
      pack.fetch("rules").map { |rule| [ "#{prefix}/#{rule.fetch('id')}", rule.fetch("sql") ] }
    end
  end

  class InvalidRuleColumn < StandardError
    attr_reader :ref, :sql

    def initialize(ref, sql, error)
      @ref = ref
      @sql = sql
      super("#{ref}: #{error.message}")
    end
  end

  # Prepare against the test schema on a separate connection so the scalar
  # placeholders cannot replace functions used by the conformance examples.
  def check_columns(rules)
    SQLite3::Database.new(ActiveRecord::Base.connection_db_config.database, readonly: true) do |db|
      %w[now unix_timestamp greatest json_unquote json_extract_path_text char_length].each do |name|
        db.create_function(name, -1) { raise "Schema checks must never execute a rule" }
      end
      rules.each do |ref, sql|
        # Only the dialect-specific clock expressions need syntax changes.
        [ OperationalPack::Mysql.new, OperationalPack::Postgresql.new ].each do |dialect|
          sql = sql.gsub(dialect.ago, "?").gsub(dialect.now, "CURRENT_TIMESTAMP")
        end
        db.prepare("EXPLAIN #{sql}") { |_| }
      rescue SQLite3::SQLException => error
        raise InvalidRuleColumn.new(ref, sql, error)
      end
    end
  end

  it "rejects a checksummed new release that references a removed column" do
    Dir.mktmpdir do |dir|
      file = Pathname(dir).join("syrus_smoke/v2.json")
      file.dirname.mkpath
      pack = read_json(root.join("syrus_smoke/v1.json"))
      pack["version"] = 2
      pack.fetch("rules").first["sql"] = "SELECT x.id FROM jobs x WHERE x.removed_column IS NULL"
      file.write(JSON.generate(pack))
      File.write("#{file}.sha256", Digest::SHA256.file(file).hexdigest)

      expect { check_columns(releases(Pathname(dir))) }.to raise_error(InvalidRuleColumn) do |error|
        expect(error.ref).to eq("syrus_smoke/v2/#{pack.fetch('rules').first.fetch('id')}")
        expect(error.sql).to eq(pack.fetch("rules").first.fetch("sql"))
        expect(error.cause).to be_a(SQLite3::SQLException)
      end
    end
  end

  it "matches every built-in rule to semantic evidence or an explicit list of source tables" do
    links = read_json(root.join("coverage.json"))
    subjects = []
    tables.each do |name, entry|
      next unless entry.fetch("classification") == "semantic"

      refs = entry.fetch("reason").scan(%r{([\w-]+/v\d+/[\w-]+) — \S}).flatten
      expect(refs).not_to be_empty, name
      refs.each { |ref| subjects << [ ref, name ] }
    end
    rules = releases(root)
    check_columns(rules)
    expect(rules.map(&:first)).to match_array(links.keys + subjects.map(&:first))
    rules.each do |ref, sql|
      # Bundled queries use literal, unquoted table names and named CTEs.
      ctes = sql.scan(/(\w+)\s+AS\s*\(/i).flatten
      sources = sql.scan(/\b(?:FROM|JOIN)\s+(\w+)/i).flatten.uniq - ctes
      expect(sources).not_to be_empty, ref
      expect(sources - tables.keys).to be_empty, ref
      if links.key?(ref)
        expect(links.fetch(ref)).to match_array(sources), ref
      else
        expect(subjects).to include([ ref, sql[/FROM (\w+) x/, 1] ])
      end
    end
  end

  it "matches plugin owners, table subjects and versioned references in both directions" do
    Rails.root.glob("plugins/*/config/invariant_packs").each do |directory|
      owner = directory.parent.parent.basename.to_s
      manifest = read_json(directory.join("coverage.json"))
      expect(manifest.fetch("owner")).to eq(owner)
      links = manifest.fetch("tables")
      rules = releases(directory)
      check_columns(rules.reject { |ref, _| ref.start_with?("search_") })
      expect(rules.map(&:first)).to match_array(links.values)
      rules.each do |ref, sql|
        expect(ref).to match(%r{\A(?:plugin|search)_#{Regexp.escape(owner)}/})
        table = links.key(ref)
        expect(sql[/FROM (\w+) x/, 1]).to eq(table), ref
        expect(tables).to have_key(table) unless ref.start_with?("search_")
      end
    end
  end
end
