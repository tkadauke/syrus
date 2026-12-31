require "rails_helper"

RSpec.describe ToolProbe do
  it "names the first program a command starts with that the target does not have" do
    available = ->(program) { program == "present" }

    expect(described_class.first_missing("present && xcodegen generate", &available)).to eq("xcodegen")
    expect(described_class.first_missing("present --flag", &available)).to be_nil
  end

  it "looks through env assignments and wrappers, and probes the tool mise runs" do
    expect(described_class.programs("FOO=1 env BAR=2 xcodegen generate")).to eq(%w[xcodegen])
    expect(described_class.programs("mise exec go@1.26 -- go mod download")).to eq(%w[mise go])
  end

  it "probes at most a bounded number of programs of a long command" do
    probed = []
    command = (1..40).map { |i| "tool#{i} run" }.join(" && ")

    expect(described_class.first_missing(command) { |program| probed << program; true }).to be_nil
    expect(probed.size).to eq(described_class::MAX_PROBED_PROGRAMS)
  end

  it "stops probing once the total probe budget is spent" do
    stub_const("ToolProbe::TOTAL_PROBE_BUDGET", -1)
    probed = []

    expect(described_class.first_missing("a && b") { |program| probed << program; false }).to be_nil
    expect(probed).to be_empty
  end

  it "ignores shell builtins" do
    expect(described_class.programs("cd cli && export A=1 && bundle install")).to eq(%w[bundle])
  end

  describe ".missing_for" do
    before do
      target
      allow(ProcessRunner.backend).to receive(:run).and_call_original
    end

    let_it_be(:run) { Factories.job_with_run.initial_run }
    let(:workflow) { run.workflow }
    let(:target) { { env: { "A" => "1" }, mounts: ProcessRunner.probe_mounts, run: run, workflow: workflow } }

    it "asks the execution backend, through ProcessRunner with the failed command's environment, and not this host's PATH" do
      probed = []
      allow(ProcessRunner.backend).to receive(:run).with(have_attributes(run: run)) do |request|
        probed << request
        result_for(exit_status: request.command.last == "bundle" ? 0 : described_class::NOT_FOUND_EXIT)
      end

      missing = described_class.missing_for({ "exit_status" => 127, "command" => "bundle install && xcodegen generate" }, **target)

      expect(missing).to eq("xcodegen")
      expect(probed.map { |o| o.command.last }).to eq(%w[bundle xcodegen])
      expect(probed).to all(have_attributes(env: { "A" => "1" }, run: run, workflow: workflow, kind: "prepare"))
    end

    def result_for(exit_status:, timed_out: false, stopped: false)
      ProcessRunner::Result.new(exit_status:, timed_out:, stopped:, silent_timed_out: false,
        operator_killed: false, aliveness_failed: false, duration_s: 0, spawned_process_id: nil)
    end

    it "does not call a program missing when the probe timed out or failed some other way" do
      [ { timed_out: true, exit_status: nil }, { stopped: true, exit_status: nil }, { exit_status: 1 }, { exit_status: 255 } ].each do |attrs|
        allow(ProcessRunner.backend).to receive(:run).with(have_attributes(run: run)).and_return(result_for(**attrs))

        expect(described_class.missing_for({ "exit_status" => 127, "command" => "xcodegen generate" }, **target)).to be_nil
      end
    end

    it "treats a probe that raises as inconclusive instead of masking the prepare failure" do
      allow(ProcessRunner.backend).to receive(:run).with(have_attributes(run: run)).and_raise(Execution::Router::BackendUnavailable)

      expect(described_class.missing_for({ "exit_status" => 127, "command" => "xcodegen generate" }, **target)).to be_nil
    end

    it "does not probe a failure that is not the shell's command-not-found status" do
      expect(ProcessRunner.backend).not_to receive(:run).with(have_attributes(kind: "prepare"))

      expect(described_class.missing_for({ "exit_status" => 1, "command" => "xcodegen" }, **target)).to be_nil
    end
  end
end
