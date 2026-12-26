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
    it "reports only executables the preflight recorded, whatever the output says" do
      commands = [
        { "command" => "bin/setup --quiet", "could_not_start" => true, "missing_executable" => "bin/setup", "output_tail" => "other-tool: command not found" },
        { "command" => "bin/specs", "could_not_start" => true, "output_tail" => "ghost: command not found" }
      ]

      expect(runner.send(:missing_executables, commands)).to eq([ "bin/setup" ])
    end

    describe "preflight" do
      before { FileUtils.mkdir_p(runner.send(:path)) }

      def entry_for(command)
        runner.send(:run_command, command, timeout: 30, kind: "prepare", required: true)
      end

      it "names a plain command whose first word does not resolve" do
        expect(entry_for("definitely-missing-tool --x")).to include("could_not_start" => true, "missing_executable" => "definitely-missing-tool")
      end

      it "does not name an executable when the preflight itself was inconclusive" do
        inconclusive = [
          { timed_out: true, exit_status: nil }, { stopped: true, exit_status: 143 },
          { operator_killed: true, exit_status: 137 }, { aliveness_failed: true, exit_status: 1 },
          { exit_status: nil }, { exit_status: 2 }
        ].map do |attrs|
          ProcessRunner::Result.new(**{ timed_out: false, stopped: false, silent_timed_out: false, operator_killed: false,
                                        aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil }.merge(attrs))
        end
        inconclusive.each do |result|
          allow(ProcessRunner).to receive(:new).and_wrap_original do |orig, **kw|
            kw[:command]&.include?("preflight") ? instance_double(ProcessRunner, run: result) : orig.call(**kw)
          end
          expect(runner.send(:unresolvable_executable, "definitely-missing-tool --x")).to be_nil, result.inspect
        end
      end

      it "does not name an executable for compound, multiline, wrapper, assignment or script-propagated 127s" do
        FileUtils.mkdir_p(runner.send(:path).join("bin"))
        File.write(runner.send(:path).join("bin/setup"), "#!/bin/sh\nghost-tool\n")
        FileUtils.chmod(0o755, runner.send(:path).join("bin/setup"))
        [
          "false || missing-installer", "true\nmissing-installer", "sh -c missing-installer", "env missing-installer",
          "FOO=1 missing-installer", "bin/setup"
        ].each do |command|
          entry = entry_for(command)
          expect(entry["could_not_start"]).to eq(true), command
          expect(entry).not_to have_key("missing_executable"), command
        end
      end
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

    it "does not follow a repository lockfile symlink outside the workspace" do
      FileUtils.mkdir_p(runner.send(:path))
      lockfile = runner.send(:path).join("Gemfile.lock")
      FileUtils.rm_f(lockfile)
      outside = Tempfile.new("outside-gemfile-lock")
      outside.write("GEM\n  specs:\n    pg (1.5.0)\n")
      outside.flush
      File.symlink(outside.path, lockfile)

      expect(RepositoryExecutionProbeRunner::ServiceProbe.needed(runner.send(:path))).to eq([])
    ensure
      FileUtils.rm_f(lockfile) if lockfile
      outside&.close!
    end

    it "does not read a lockfile larger than the service probe limit" do
      FileUtils.mkdir_p(runner.send(:path))
      lockfile = runner.send(:path).join("Gemfile.lock")
      FileUtils.rm_f(lockfile)
      File.open(lockfile, "wb") do |file|
        file.seek(RepositoryExecutionProbeRunner::ServiceProbe::LOCKFILE_MAX_BYTES)
        file.write("\0")
      end

      expect(RepositoryExecutionProbeRunner::ServiceProbe.needed(runner.send(:path))).to eq([])
    end
  end
end
