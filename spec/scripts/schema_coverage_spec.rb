# frozen_string_literal: true

require "rails_helper"
require "active_record/connection_adapters/sqlite3_adapter"
require "active_support/all"
require "sqlite3"
require "tempfile"
require "yaml"
require_relative "../../script/schema_coverage"

RSpec.describe SchemaCoverage do
  let(:rules) { described_class::Rules.new }
  let(:db) { SQLite3::Database.new(":memory:") }

  def violations(id)
    db.execute(rules.entries.fetch(id).fetch(:sql).fetch(:sqlite)).flatten.sort
  end

  it "distinguishes missing parents, incomplete pairs, typed orphans and counter drift" do
    db.execute_batch(<<~SQL)
      CREATE TABLE parents (id INTEGER, children_count INTEGER);
      CREATE TABLE children (id INTEGER, parent_id INTEGER, owner_type TEXT, owner_id INTEGER);
      INSERT INTO parents VALUES (1, 2), (2, 0), (3, 1), (4, NULL);
      INSERT INTO children VALUES (1, 1, 'Parent', 1), (2, 1, 'Other', 42), (3, NULL, NULL, NULL),
        (4, 7, 'Parent', 7), (5, NULL, NULL, 1), (6, NULL, 'Parent', NULL);
    SQL
    rules.orphan("children", "parent_id", "parents", "id", "Child.parent")
    rules.pair("children", "owner_type", "owner_id", "Child.owner")
    rules.typed_orphan("children", "owner_type", "owner_id", "Parent", "parents", "id", "Parent.children")
    rules.counter("children", "parent_id", "parents", "id", "children_count", "Child.parent")

    expect(violations("children_orphan_parent_id")).to eq([ 4 ])
    expect(violations("children_pair_owner_id")).to eq([ 5, 6 ])
    expect(violations("children_typed_orphan_owner_id_parents")).to eq([ 4 ])
    expect(violations("parents_counter_children_count")).to eq([ 3, 4 ])
  ensure
    db.close
  end

  it "respects partial indexes on both sides, nulls, scopes and stored enum values" do
    db.execute_batch(<<~SQL)
      CREATE TABLE items (id INTEGER, scope INTEGER, code TEXT, active INTEGER);
      INSERT INTO items VALUES (1, 1, 'a', 1), (2, 1, 'a', 0), (3, 2, 'a', 1),
        (4, 1, 'b', 1), (5, 1, 'b', 1), (6, 1, NULL, 1), (7, 1, NULL, 1), (8, 1, 'A', 2);
    SQL
    index = Struct.new(:name, :columns, :where).new("codes", %w[scope code], "active = 1")
    rules.unique("items", index)
    rules.domain("items", "active", [ 1, 0 ], "Item.enum")
    rules.domain("items", "code", [ "b", "a", "can't" ], "Item.enum")
    rules.natural("items", %w[code scope], true, "Item.uniqueness")

    expect(violations("items_unique_codes")).to eq([ 4, 5 ])
    expect(rules.entries.fetch("items_unique_codes")[:sql]).not_to have_key(:mysql)
    expect(violations("items_domain_active")).to eq([ 8 ])
    expect(violations("items_domain_code")).to eq([ 8 ])
    expect(rules.entries.fetch("items_domain_code")[:sql][:mysql]).to include("BINARY s.code")
    expect(violations("items_natural_code_scope")).to eq([ 1, 2, 4, 5, 8 ])
  ensure
    db.close
  end

  it "tracks forward plugin references across renames without executing migration code" do
    Tempfile.create([ "migration", ".rb" ]) do |file|
      file.write(<<~SOURCE)
        class MoveRecords
          RENAMES = { records: :items }.freeze
          def up
            raise "must not execute"
            create_table :records do |t|
              t.references :user, foreign_key: true
            end
            RENAMES.each { |from, to| rename_table from, to }
            add_foreign_key :items, :teams, column: :owner_id, primary_key: :code
          end
          def down
            drop_table :items
          end
        end
      SOURCE
      file.flush
      scan = described_class::Migrations.new.scan([ file.path ])
      expect(scan.sources.keys).to eq([ "items" ])
      expect(scan.references.fetch("items")).to eq([
        [ "user_id", "users", "id", file.path ], [ "owner_id", "teams", "code", file.path ]
      ])
    end
  end

  it "rejects unsupported classifications, unexplained exclusions and stale entries" do
    policy = { "classification" => "excluded", "owner" => "Search", "reason" => "Rebuilt index" }
    expect(described_class.classifications({ "items" => policy }, [ "items" ])["items"]).to eq(policy.symbolize_keys)
    %w[classification owner reason].each do |key|
      expect { described_class.classifications({ "items" => policy.merge(key => " ") }, [ "items" ]) }
        .to raise_error(RuntimeError)
    end
    expect { described_class.classifications({ "items" => policy }, []) }.to raise_error(RuntimeError)
  end

  def generate_for_items(policies: {}, &definition)
    connection = ActiveRecord::ConnectionAdapters::SQLite3Adapter.new(adapter: "sqlite3", database: ":memory:")
    connection.create_table(:items, &definition)
    # Registered domains also emit SQLite queries which the generator explains.
    connection.create_table(:jobs) { |table| table.string :kind }
    connection.create_table(:workflows) { |table| table.string :trigger_kind }
    connection.create_table(:steps) { |table| table.string :kind }
    schema = described_class::Migrations.new
    schema.sources["items"] << "db/schema.rb"
    allow(YAML).to receive(:safe_load_file).and_call_original
    allow(YAML).to receive(:safe_load_file).with(%r{/schema_coverage/classifications\.yml\z}).and_return(policies)
    described_class.new(connection, described_class::Migrations.new, schema, []).generate
  ensure
    connection&.disconnect!
  end

  it "renders quoted check identifiers per adapter without rewriting string literals" do
    expression = %q{length(trim("sql")) > 0 AND "label" <> 'don''t change "sql"'}
    files = generate_for_items do |table|
      table.text :sql
      table.text :label
      table.check_constraint(expression, name: "definition")
    end

    sql = %w[mysql sqlite].to_h do |adapter|
      rules = JSON.parse(files.fetch("#{adapter}.json")).fetch("rules")
      [ adapter, rules.find { |rule| rule.fetch("id") == "items_check_definition" }.fetch("sql") ]
    end
    expect(sql.fetch("mysql")).to end_with(
      %q{WHERE NOT (length(trim(`sql`)) > 0 AND `label` <> 'don''t change "sql"')})
    expect(sql.fetch("sqlite")).to end_with("WHERE NOT (#{expression})")
  end

  it "refuses to treat an id-only table as covered without a classification" do
    expect { generate_for_items }.to raise_error(RuntimeError)
    policy = { "classification" => "excluded", "owner" => "Search", "reason" => "Rebuilt index" }
    files = generate_for_items(policies: { "items" => policy })
    expect(JSON.parse(files.fetch("coverage.json")).dig("tables", "items")).to include(policy)
  end

  it "uses the shared profile domain even when a scoped subclass accepts only MySQL" do
    file = File.expand_path("../../db/invariant_candidates/sqlite.json", __dir__)
    candidate = JSON.parse(File.read(file)).fetch("rules").find { |rule| rule.fetch("id") == "mysql_connections_domain_engine" }
    db.execute_batch(<<~SQL)
      CREATE TABLE mysql_connections (id INTEGER, engine TEXT);
      INSERT INTO mysql_connections VALUES (1, 'mysql'), (2, 'postgresql'), (3, 'unknown');
    SQL
    expect(db.execute(candidate.fetch("sql"))).to eq([ [ 3 ] ])
  ensure
    db.close
  end

  it "links every committed candidate to classified evidence and keeps releases separate" do
    root = File.expand_path("../../db/invariant_candidates", __dir__)
    coverage = JSON.parse(File.read("#{root}/coverage.json"))
    tables = coverage.fetch("tables")
    tables.each_value do |table|
      if table.fetch("classification") == "structural"
        expect(table.fetch("rules")).not_to be_empty
      else
        expect(table.fetch("owner").strip).not_to be_empty
        expect(table.fetch("reason").strip).not_to be_empty
      end
    end
    models = tables.values.flat_map { |table| table.fetch("models") } + coverage.fetch("other_models").pluck("model")
    expect(models).to eq(models.uniq)
    expect(tables.fetch("jobs").fetch("models")).to include("Job")
    expect(tables.fetch("jobs").fetch("rules").fetch("jobs_domain_state")["sources"]).to include("Job.aasm")
    expect(tables.fetch("steps").fetch("rules").fetch("steps_domain_kind")["sources"]).to include("Step::Kind")
    evidence = tables.values.flat_map { |table| table.fetch("rules", {}).to_a }.to_h
    %w[mysql sqlite].each do |adapter|
      file = JSON.parse(File.read("#{root}/#{adapter}.json"))
      expect(file).to include("status" => "candidate", "adapter" => adapter)
      expect(file.keys).not_to include("version")
      ids = file.fetch("rules").pluck("id")
      expect(ids).to eq(evidence.select { |_, info| info.fetch("adapters").include?(adapter) }.keys.sort)
      expect(ids).to all(match(/\A[a-z][a-z0-9_-]{0,49}\z/))
      expect(file.fetch("rules").pluck("sql")).to all(start_with("SELECT s.id AS row_id FROM "))
    end
  end
end
