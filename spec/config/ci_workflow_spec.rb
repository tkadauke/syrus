# frozen_string_literal: true

require "yaml"
require "rails_helper"

RSpec.describe "CI workflow" do
  let(:workflow_path) { Rails.root.join(".github/workflows/ci.yml") }
  let(:workflow) { YAML.safe_load(workflow_path.read) }

  it "installs Node dependencies before running RSpec" do
    steps = workflow.dig("jobs", "rspec", "steps")
    run_steps = steps.filter_map { |step| step["run"] }
    # Each RSpec shard runs `bin/rspec-ci $(bin/rspec-shard-files ...)`.
    rspec_step_index = run_steps.index { |command| command.start_with?("bin/rspec-ci ") }
    expect(rspec_step_index).to be_present
    expect(run_steps.index("npm ci")).to be < rspec_step_index
    expect(steps).to include(
      a_hash_including(
        "uses" => "actions/setup-node@v7",
        "with" => a_hash_including("node-version" => 22)
      )
    )
  end

  it "installs the CLI Go toolchain before running RSpec" do
    steps = workflow.dig("jobs", "rspec", "steps")
    setup_go_index = steps.index { |step| step["uses"].to_s.start_with?("actions/setup-go@") }
    rspec_index = steps.index { |step| step["run"].to_s.start_with?("bin/rspec-ci ") }

    expect(setup_go_index).to be_present
    expect(setup_go_index).to be < rspec_index
    expect(steps.fetch(setup_go_index)).to include(
      "uses" => a_string_starting_with("actions/setup-go@"),
      "with" => a_hash_including(
        "go-version-file" => "cli/go.mod",
        "cache-dependency-path" => "cli/go.sum"
      )
    )
  end

  # bin/release-cli runs this suite before building the release tarballs. CI
  # must run it on every push too, or a broken CLI test is first seen as a
  # failed release weeks after the commit that broke it.
  it "runs the same CLI Go suite the release runs" do
    cli = workflow.dig("jobs", "cli")
    expect(cli).to be_present
    expect(cli["steps"]).to include(a_hash_including("uses" => a_string_starting_with("actions/setup-go@"), "with" => a_hash_including("go-version-file" => "cli/go.mod")))
    expect(cli["steps"]).to include(a_hash_including("working-directory" => "cli", "run" => "go test ./..."))
    expect(Rails.root.join("bin/release-cli").read).to include('(cd "$ROOT/cli" && go test ./...)')
  end

  it "leaves enough time for the complete React coverage suite" do
    expect(workflow.dig("jobs", "react", "timeout-minutes")).to be >= 30
  end

  it "keeps the React suite on its validated runner image" do
    expect(workflow.dig("jobs", "react", "runs-on")).to eq("ubuntu-24.04")
  end
end
