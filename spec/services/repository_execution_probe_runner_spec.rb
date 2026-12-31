require "rails_helper"

RSpec.describe RepositoryExecutionProbeRunner do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user:) }
  let(:probe) { RepositoryExecutionProbe.create!(repository:, requested_by: user, result: {}) }
  let(:git) { GitRunner.new }
  let(:files) { {} }

  # Supply the remote checkout at the Git boundary. The runner owns the
  # disposable destination, command execution, result and cleanup.
  def run_probe(*commands, grader: "true")
    files[".syrus.yml"] = { prepare: commands, grade: [ { name: "specs", run: grader } ] }.to_json
    allow(git).to receive(:run) do |operation, *args, **|
      case operation
      when "clone"
        @checkout = Pathname.new(args.last)
        files.each do |name, contents|
          file = @checkout.join(name)
          file.dirname.mkpath
          file.write(contents)
          file.chmod(0o755) if name.start_with?("bin/")
        end
      when "rev-parse"
        "abc123"
      end
    end

    described_class.new(probe, git: git).call
    probe.reload.result
  end

  it "records a required command startup failure and always removes the checkout" do
    result = run_probe("missing-setup")

    expect(probe).to be_blocked
    expect(probe).to be_implementation_blocking
    expect(result).to include("cleanup" => "completed", "summary" => a_string_matching(/first implementation run is blocked/))
    expect(result.fetch("commands").sole).to include("required" => true, "could_not_start" => true, "exit_status" => 127)
    expect(@checkout).not_to exist
  end

  it "records a successful bounded grader probe" do
    files["bin/specs"] = "#!/bin/sh\nexit 0\n"
    result = run_probe("true", grader: "bin/specs")

    expect(probe).to be_succeeded
    expect(result.fetch("commands")).to match([
      include("kind" => "prepare", "command" => "true", "success" => true),
      include("kind" => "grader", "command" => "bin/specs", "success" => true)
    ])
    expect(result["cleanup"]).to eq("completed")
  end

  describe "missing executables and services" do
    it "reports only executables the preflight recorded, whatever the output says" do
      files["bin/specs"] = "#!/bin/sh\necho 'ghost: command not found'\nexit 127\n"
      result = run_probe("bin/setup --quiet", "bin/specs")

      expect(result.fetch("commands").last).to include("could_not_start" => true, "output_tail" => "ghost: command not found")
      expect(result.fetch("missing_executables")).to eq([ "bin/setup" ])
    end

    describe "preflight" do
      def entry_for(command)
        run_probe(command).fetch("commands").first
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
            orig.call(**kw).tap do |process|
              allow(process).to receive(:run).and_return(result) if kw[:command]&.include?("preflight")
            end
          end
          entry = entry_for("definitely-missing-tool --x")
          expect(entry["could_not_start"]).to be(true)
          expect(entry).not_to have_key("missing_executable"), result.inspect
        end
      end

      it "does not name an executable for compound, multiline, wrapper, assignment or script-propagated 127s" do
        files["bin/setup"] = "#!/bin/sh\nghost-tool\n"
        [
          "false || missing-installer", "true\nmissing-installer", "sh -c missing-installer", "env sh -c missing-installer",
          "FOO=1 missing-installer", "bin/setup"
        ].each do |command|
          entry = entry_for(command)
          expect(entry["could_not_start"]).to eq(true), command
          expect(entry).not_to have_key("missing_executable"), command
        end
      end
    end

    it "does not infer a missing service from output text" do
      result = run_probe("echo 'could not connect to server: redis connection refused'; exit 1")

      expect(probe).to be_failed
      expect(result.fetch("missing_services")).to be_empty
    end

    it "reports a locked service client whose default port refuses connections, only after a failure" do
      files["Gemfile.lock"] = "GEM\n  specs:\n    pg (1.5.0)\n    redis (5.0.0)\n"
      allow(Socket).to receive(:tcp).and_call_original
      allow(Socket).to receive(:tcp).with("127.0.0.1", 5432, any_args).and_raise(Errno::ECONNREFUSED)
      allow(Socket).to receive(:tcp).with("127.0.0.1", 6379, any_args).and_yield

      expect(run_probe("false").fetch("missing_services")).to eq([ "postgresql" ])
      expect(run_probe("true").fetch("missing_services")).to be_empty
      expect(probe).to be_succeeded
    end

    around do |example|
      Dir.mktmpdir("service-probe") do |dir|
        @workspace = Pathname.new(dir)
        example.run
      end
    end

    it "does not follow a repository lockfile symlink outside the workspace" do
      lockfile = @workspace.join("Gemfile.lock")
      outside = Tempfile.new("outside-gemfile-lock")
      outside.write("GEM\n  specs:\n    pg (1.5.0)\n")
      outside.flush
      File.symlink(outside.path, lockfile)

      expect(RepositoryExecutionProbeRunner::ServiceProbe.needed(@workspace)).to eq([])
    ensure
      FileUtils.rm_f(lockfile) if lockfile
      outside&.close!
    end

    it "does not read a lockfile larger than the service probe limit" do
      lockfile = @workspace.join("Gemfile.lock")
      File.open(lockfile, "wb") do |file|
        file.seek(RepositoryExecutionProbeRunner::ServiceProbe::LOCKFILE_MAX_BYTES)
        file.write("\0")
      end

      expect(RepositoryExecutionProbeRunner::ServiceProbe.needed(@workspace)).to eq([])
    end
  end
end
