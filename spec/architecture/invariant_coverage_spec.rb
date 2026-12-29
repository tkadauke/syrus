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
    review = SchemaCoverage::Review.new([], { "tables" => {} }, db: nil, queries: [])
    allow(review).to receive(:inventory).and_return("identifiers" => [ "items.source_id" ])
    entry = { "owner" => "Search", "reason" => "External source", "items" => [ "items.source_id" ] }
    check = ->(*groups) { review.check!("identifiers" => groups) }
    expect { check.call(entry) }.not_to raise_error
    expect { check.call }.to raise_error(/uncovered .*items.source_id/)
    expect { check.call(entry.merge("items" => [ "old" ])) }.to raise_error(/stale .*old/)
    expect { check.call(entry, entry) }.to raise_error(/duplicate .*items.source_id/)
    %w[owner reason].each do |key|
      expect { check.call(entry.merge(key => " ")) }.to raise_error(/Unjustified/)
    end
  end
end
