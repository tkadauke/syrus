# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

RSpec.describe WorkEngine::Simulation::Cli do
  around do |example|
    Dir.mktmpdir("work_engine_simulations") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  def write_scenario(name, contents)
    path = Pathname(@dir).join(name)
    path.write(contents)
    path
  end

  it "runs every scenario in the default directory when no path is supplied" do
    write_scenario("a_first.yml", "name: first scenario\n")
    write_scenario("b_second.yml", <<~YAML)
      name: second scenario
      expected_status: stuck
      max_ticks: 1
      jobs:
        pending:
          state: running
          workflow:
            kind: initial
            state: running
            steps:
              - kind: implement
                state: running
                run: { state: running }
      outcomes: { default: pending }
    YAML
    stub_const("WorkEngine::Simulation::Cli::DEFAULT_SCENARIO_PATH", Pathname(@dir))

    status = described_class.new(argv: [], out: out, err: err).call

    expect(status).to eq(0)
    expect(out.string).to include("first scenario: success", "second scenario: stuck")
    expect(out.string).to include("work-engine simulations passed (2 scenarios)")
  end

  it "reports a scenario-level exception as that scenario's failure instead of aborting the rest of the batch" do
    write_scenario("a_broken.yml", <<~YAML)
      name: broken scenario
      jobs:
        first: { depends_on: [second] }
        second: { depends_on: [first] }
    YAML
    write_scenario("b_good.yml", "name: good scenario\n")

    status = described_class.new(argv: [ @dir ], out: out, err: err).call

    expect(status).to eq(1)
    expect(out.string).to include("good scenario: success after")
    expect(err.string).to include("broken scenario: error after 0 ticks")
    expect(err.string).to include("ArgumentError")
    expect(err.string).to include("work-engine simulations failed (1/2 scenarios)")
  end

  it "still reports a usage error when argument parsing fails before any scenario runs" do
    status = described_class.new(argv: [ "--max-ticks" ], out: out, err: err).call

    expect(status).to eq(2)
    expect(err.string).to include("missing value for --max-ticks")
    expect(err.string).to include("usage: bin/simulator")
  end
end
