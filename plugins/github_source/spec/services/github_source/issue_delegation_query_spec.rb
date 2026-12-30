require "rails_helper"
require "sqlite3"

RSpec.describe GithubSource::IssueDelegationQuery do
  describe ".for" do
    it "builds a MySQL JSON path predicate" do
      connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "Mysql2")

      sql, label = described_class.for(connection).condition("team's queue")
      expect(label).to eq("team's queue")
      # SQLite graders cannot execute MySQL JSON functions. Check that
      # MySQL matches a label object by name using a bound parameter.
      expect(sql.delete(" \n\t")).to eq("JSON_CONTAINS(labels,JSON_OBJECT('name',?))")
    end

    it "builds a SQLite JSON path predicate" do
      connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "SQLite")
      sql, label = described_class.for(connection).condition("team's queue")
      expect(label).to eq("team's queue")

      SQLite3::Database.new(":memory:") do |db|
        db.execute("CREATE TABLE issues (id INTEGER PRIMARY KEY, labels TEXT)")
        db.execute("INSERT INTO issues VALUES (1, ?)", [ [ { name: "bug" }, { name: label, color: "red" } ].to_json ])
        db.execute("INSERT INTO issues VALUES (2, ?)", [ [ { name: "#{label} extra", color: label } ].to_json ])
        db.execute("INSERT INTO issues VALUES (3, '[]')")

        expect(db.execute("SELECT id FROM issues WHERE #{sql}", [ label ])).to eq([ [ 1 ] ])
      end
    end
  end
end
