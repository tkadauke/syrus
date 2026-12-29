require "rails_helper"
require "sqlite3"
require "open3"

RSpec.describe "Syrus core semantic rule pack v1" do
  directory = File.join(DataInvariants::RulePack::ROOT, "syrus_core")
  manifest = File.read("#{directory}/v1.json")
  rules = JSON.parse(manifest).fetch("rules")
  fixtures = YAML.safe_load_file(File.join(__dir__, "fixtures/syrus_core.yml"))

  it "links each subject to its reviewed rule and rationale alongside the generated baselines" do
    tables = JSON.parse(Rails.root.join("db/invariant_candidates/coverage.json").read).fetch("tables")
    links = tables.flat_map do |name, entry|
      entry["reason"].to_s.scan(%r{syrus_core/v1/(\w+) — \S}).flatten.map do |id|
        expect(entry).to include("classification" => "semantic", "owner" => "Syrus")
        expect(entry.fetch("rules")).not_to be_empty
        [ name, id ]
      end
    end
    expect(links).to match_array(rules.map { |rule| [ rule.fetch("sql")[/FROM (\w+) x/, 1], rule.fetch("id") ] })
  end

  it "loads the released definitions and reproduces them from the reviewed queries" do
    DataInvariants::RulePack.load("syrus_core", version: 1)
    output, status = Open3.capture2(RbConfig.ruby, "#{directory}/v1.rb")
    expect(status).to be_success
    expect(output).to eq(manifest)
    ids = rules.pluck("id")
    expect(fixtures.keys).to match_array(ids)
    expect(Dir.children("#{directory}/v1")).to match_array(ids.map { |id| "#{id}.sql" })
  end

  # Copy column names and types without constraints into an isolated database.
  # This permits impossible states without bypassing safeguards on the app DB.
  def create_table(db, table)
    columns = ActiveRecord::Base.connection.columns(table)
    definitions = columns.map { |column| "`#{column.name}` #{column.sql_type}" }
    db.execute("CREATE TABLE `#{table}` (#{definitions.join(', ')})")
  end

  def insert_row(db, table, row)
    columns = row.keys.map { |key| "`#{key}`" }.join(", ")
    placeholders = Array.new(row.size, "?").join(", ")
    db.execute("INSERT INTO `#{table}` (#{columns}) VALUES (#{placeholders})", row.values)
  end

  rules.each do |rule|
    id = rule.fetch("id")
    it "reports exactly the bad #{id} identities with the declared evidence" do
      data = fixtures.fetch(id)
      sql = rule.fetch("sql")
      table = sql[/FROM (\w+) x/, 1]
      target = DataInvariants::Target.new(adapter: "syrus")
      query = DataInvariants::RuleDefinition.draft(target.rules.build(name: id),
        adapter: "syrus", **rule.except("id").symbolize_keys)
      expect(query.evaluation.fetch("identity_columns")).to eq([ "row_id" ])
      expect(query.page_size).to eq(250)
      expect(rule.fetch("settings")).to include("timeout_ms" => 5000, "max_rows" => 5000, "max_bytes" => 2097152)

      SQLite3::Database.new(":memory:") do |db|
        db.results_as_hash = true
        sql.scan(/(?:FROM|JOIN) (\w+)/).flatten.uniq.each { |name| create_table(db, name) }
        data.fetch("related", {}).each do |name, rows|
          rows.each { |row| insert_row(db, name, row) }
        end
        # IDs 101 onward are controls. Low IDs identify each corruption.
        expect(data.fetch("valid")).not_to be_empty
        data.fetch("valid").each.with_index(101) { |row, key| insert_row(db, table, row.merge("id" => key)) }
        binds = query.query_binds.map(&:value)
        expect(db.execute(query.query_sql, binds)).to be_empty
        invalid = data.fetch("invalid")
        expect(invalid).not_to be_empty
        invalid.each.with_index(1) { |row, key| insert_row(db, table, row.merge("id" => key)) }
        rows = db.execute(query.query_sql, binds)
        expect(rows.pluck("row_id")).to eq((1..invalid.size).to_a)
        expect(rows.first.keys).to match_array([ "row_id" ] + rule.dig("settings", "evidence_columns"))
        db.execute("DELETE FROM `#{table}` WHERE id BETWEEN 1 AND ?", [ invalid.size ])
        expect(db.execute(query.query_sql, binds)).to be_empty
      end
    end
  end
end
