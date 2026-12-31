require "spec_helper"
require "active_support/all"
require "open3"
require_relative "../../script/schema_coverage/review"

RSpec.describe "Database invariant coverage" do
  it "rebuilds every schema, model, registry and migration entry against isolated SQLite" do
    output, status = Open3.capture2e(RbConfig.ruby, "bin/generate-schema-coverage", "--check")
    expect(status).to be_success, output
  end

  it "rejects uncovered concepts and stale, repeated or unjustified exceptions" do
    table = { "unresolved_ids" => [ "source_id" ], "plugin_migrations" => Dir["plugins/*/db/migrate/*.rb"] }
    review = SchemaCoverage::Review.new([], { "tables" => { "items" => table } }, db: nil, queries: [])
    entry = { "owner" => "Search", "reason" => "External source", "items" => [ "items.source_id" ] }
    check = ->(*groups) { review.check!(review.inventory.transform_values { [] }.merge("identifiers" => groups)) }
    expect { check.call(entry) }.not_to raise_error
    expect { check.call }.to raise_error(RuntimeError)
    expect { check.call(entry, entry.merge("items" => [ "old" ])) }.to raise_error(RuntimeError)
    expect { check.call(entry, entry) }.to raise_error(RuntimeError)
    %w[owner reason].each do |key|
      expect { check.call(entry.merge(key => " ")) }.to raise_error(RuntimeError)
    end
  end
end
