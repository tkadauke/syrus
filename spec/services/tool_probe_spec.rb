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

  it "ignores shell builtins" do
    expect(described_class.programs("cd cli && export A=1 && bundle install")).to eq(%w[bundle])
  end

  describe ".missing_for" do
    let(:run) { instance_double(Run) }
    let(:workflow) { instance_double(Workflow) }
    let(:target) { { env: { "A" => "1" }, mounts: [], run: run, workflow: workflow } }

    it "asks the execution backend, through ProcessRunner with the failed command's environment, and not this host's PATH" do
      probed = []
      allow(ProcessRunner).to receive(:new) do |**opts|
        probed << opts
        instance_double(ProcessRunner, run: double("result", success?: opts[:command].last == "bundle"))
      end

      missing = described_class.missing_for({ "exit_status" => 127, "command" => "bundle install && xcodegen generate" }, **target)

      expect(missing).to eq("xcodegen")
      expect(probed.map { |o| o[:command].last }).to eq(%w[bundle xcodegen])
      expect(probed).to all(include(env: { "A" => "1" }, run: run, workflow: workflow, kind: "prepare"))
    end

    it "does not probe a failure that is not the shell's command-not-found status" do
      expect(ProcessRunner).not_to receive(:new)

      expect(described_class.missing_for({ "exit_status" => 1, "command" => "xcodegen" }, **target)).to be_nil
    end
  end
end
