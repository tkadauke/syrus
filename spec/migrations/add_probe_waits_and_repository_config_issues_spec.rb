require "rails_helper"
require Rails.root.join("db/migrate/20261224030000_add_probe_waits_and_repository_config_issues")

RSpec.describe AddProbeWaitsAndRepositoryConfigIssues do
  let(:migration) { described_class.new }
  let(:connection) { ActiveRecord::Base.connection }
  let(:index_name) { "idx_repository_config_issues_kind" }

  around do |example|
    example.run
  ensure
    migration.up
  end

  it "restores the unique index when the table survived a partial first run" do
    connection.remove_index :repository_config_issues, name: index_name

    expect { migration.up }.not_to raise_error

    expect(connection.index_exists?(:repository_config_issues, %i[repository_id kind], name: index_name, unique: true)).to eq(true)
  end

  it "is idempotent when everything already exists" do
    expect { 2.times { migration.up } }.not_to raise_error
  end
end
