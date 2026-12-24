require "rails_helper"

RSpec.describe RepositoryExecutionProbeRunner do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:probe) { RepositoryExecutionProbe.create!(repository:, requested_by: user, result: {}) }
  let(:runner) { described_class.new(probe, git: instance_double(GitRunner)) }

  before do
    allow(runner).to receive(:clone!) do
      FileUtils.mkdir_p(runner.send(:path))
      File.write(runner.send(:path).join(".syrus.yml"), "prepare:\n  - missing-setup\ngrade:\n  - name: specs\n    run: bin/specs\n")
    end
    allow(runner).to receive(:git_output).with("rev-parse", "HEAD").and_return("abc123\n")
  end

  it "records a required command startup failure and always removes the checkout" do
    allow(runner).to receive(:run_command) do |command, **options|
      entry = { "kind" => options[:kind], "command" => command, "required" => options[:required], "success" => false, "exit_status" => 127, "could_not_start" => true }
      runner.instance_variable_get(:@commands) << entry
      entry
    end

    runner.call

    expect(probe.reload).to be_blocked
    expect(probe).to be_implementation_blocking
    expect(probe.result).to include("cleanup" => "completed", "summary" => a_string_matching(/first implementation run is blocked/))
    expect(runner.send(:path)).not_to exist
  end

  it "records a successful bounded grader probe" do
    allow(runner).to receive(:run_command) do |command, **options|
      entry = { "kind" => options[:kind], "command" => command, "required" => options[:required], "success" => true, "exit_status" => 0, "duration_s" => 0.1 }
      runner.instance_variable_get(:@commands) << entry
      entry
    end

    runner.call

    expect(probe.reload).to be_succeeded
    expect(probe.result.fetch("commands").map { |entry| entry["command"] }).to eq([ "missing-setup", "bin/specs" ])
    expect(probe.result["cleanup"]).to eq("completed")
  end

  describe "missing executables and services" do
    it "names the first word of a command that could not start, whatever its output says" do
      commands = [
        { "command" => "bin/setup --quiet", "could_not_start" => true, "output_tail" => "other-tool: command not found" },
        { "command" => "bin/specs", "output_tail" => "ghost: command not found" }
      ]

      expect(runner.send(:missing_executables, commands)).to eq([ "bin/setup" ])
    end

    it "does not name an executable for compound commands or environment assignments" do
      commands = [
        "bundle check || missing-installer", "BUNDLE_PATH=vendor/bundle bundle check",
        "cd app && ./run", "echo $(ghost)", "a | b", "'quoted tool' --x"
      ].map { |command| { "command" => command, "could_not_start" => true } }

      expect(runner.send(:missing_executables, commands)).to eq([])
    end

    it "does not infer a missing service from output text" do
      FileUtils.rm_rf(runner.send(:path))
      commands = [ { "command" => "bin/specs", "success" => false, "output_tail" => "could not connect to server: redis connection refused" } ]

      expect(runner.send(:missing_services, commands)).to eq([])
    end

    it "reports a locked service client whose default port refuses connections, only after a failure" do
      FileUtils.mkdir_p(runner.send(:path))
      File.write(runner.send(:path).join("Gemfile.lock"), "GEM\n  specs:\n    pg (1.5.0)\n    redis (5.0.0)\n")
      allow(RepositoryExecutionProbeRunner::ServiceProbe).to receive(:reachable?) { |_host, port| port == 6379 }

      expect(runner.send(:missing_services, [ { "success" => false } ])).to eq([ "postgresql" ])
      expect(runner.send(:missing_services, [ { "success" => true } ])).to eq([])
    end
  end
end
