require "rails_helper"

RSpec.describe GitRunner, :allow_host_execution do
  describe ".remote_ref_sha" do
    let(:sha) { "c" * 40 }

    it "reads the sha of the asked ref" do
      expect(described_class.remote_ref_sha("#{sha}\trefs/heads/main\n", "refs/heads/main")).to eq(sha)
    end

    # #run merges stderr into its output, so diagnostics can come first.
    it "skips diagnostic lines that a merged stderr put ahead of the ref" do
      output = "fatal: unable to read credential helper output\n#{sha}\trefs/heads/main\n"

      expect(described_class.remote_ref_sha(output, "refs/heads/main")).to eq(sha)
    end

    it "is nil when only diagnostics came back" do
      expect(described_class.remote_ref_sha("fatal: something went wrong\n", "refs/heads/main")).to be_nil
    end

    it "ignores lines for other refs" do
      expect(described_class.remote_ref_sha("#{sha}\trefs/heads/other\n", "refs/heads/main")).to be_nil
    end
  end

  it "returns merged stdout/stderr on success" do
    output = described_class.new.run("--version")
    expect(output).to match(/git version/)
  end

  it "raises GitError with the failed command on non-zero exit" do
    expect {
      described_class.new.run("definitely-not-a-real-subcommand")
    }.to raise_error(GitRunner::GitError) do |err|
      expect(err.exit_status).not_to eq(0)
      expect(err.command).to include("definitely-not-a-real-subcommand")
    end
  end

  it "streams each output line to the log_sink as it arrives" do
    lines = []
    described_class.new(log_sink: ->(l) { lines << l }).run("--version")
    expect(lines.length).to be >= 1
    expect(lines.join).to match(/git version/)
  end

  it "retains only a bounded output tail while continuing to stream every chunk" do
    chunk = "x" * described_class::OUTPUT_TAIL_BYTES
    final = "fatal: retained tail\n"
    streamed = 0
    result = ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1,
      spawned_process_id: nil
    )
    allow(ProcessRunner).to receive(:new) do |on_output_line:, on_output_line_fragment:, **|
      3.times do
        on_output_line_fragment.call(chunk)
        streamed += chunk.bytesize
      end
      on_output_line.call(final)
      streamed += final.bytesize
      instance_double(ProcessRunner, run: result)
    end

    expect {
      described_class.new(log_sink: ->(_line) { }).run("status")
    }.to raise_error(GitRunner::GitError) do |error|
      expect(error.output.bytesize).to eq(described_class::OUTPUT_TAIL_BYTES)
      expect(error.output).to end_with(final)
    end
    expect(streamed).to eq(described_class::OUTPUT_TAIL_BYTES * 3 + final.bytesize)
  end

  # Regression: once past the cap the tail used to be re-sliced (a ~1 MB copy)
  # on every further line, so a multi-megabyte diff cost one full-tail copy
  # per line inside the shared worker process.
  it "keeps the exact last bytes of many lines without re-copying the tail per line" do
    line = "+#{'y' * 89}\n" # 91 bytes
    line_count = 200_000
    result = ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 0.1,
      spawned_process_id: nil
    )
    tails = []
    allow(GitRunner::OutputTail).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap { |tail| tails << tail }
    end
    allow(ProcessRunner).to receive(:new) do |on_output_line:, **|
      line_count.times { |i| on_output_line.call(i == line_count - 1 ? "last line\n" : line) }
      instance_double(ProcessRunner, run: result)
    end

    output = described_class.new.run("diff")

    total_bytes = line.bytesize * (line_count - 1) + "last line\n".bytesize
    expect(total_bytes).to be > described_class::OUTPUT_TAIL_BYTES * 10
    expect(output.bytesize).to eq(described_class::OUTPUT_TAIL_BYTES)
    expect(output).to end_with("#{line}last line\n")
    expected_tail = (line * (line_count - 1) + "last line\n").byteslice(-described_class::OUTPUT_TAIL_BYTES..)
    expect(output).to eq(expected_tail)
    # Each compaction follows at least OUTPUT_TAIL_BYTES of new output, so
    # their count is bounded by output volume, not by line count.
    expect(tails.sole.compactions).to be <= (total_bytes / described_class::OUTPUT_TAIL_BYTES) + 1
  end

  describe GitRunner::OutputTail do
    it "returns everything below the limit and exactly the last bytes above it" do
      tail = described_class.new(10)
      tail << "abc" << "def"
      expect(tail.to_s).to eq("abcdef")
      tail << "ghijklmnop" << "qr"
      expect(tail.to_s).to eq("ijklmnopqr")
    end
  end

  # Regression: on a macOS worker git runs with a cleared environment, so an
  # inherited credential helper (Xcode's osxkeychain) tried to store the URL
  # token after every authenticated call and printed "fatal: failed to
  # store: ..." into the output of a command that had succeeded.
  describe "credential helpers" do
    def repo_with_helper(dir)
      system("git", "init", "-q", dir, exception: true)
      system("git", "-C", dir, "config", "credential.helper", "inherited-helper", exception: true)
    end

    it "resets the helper list for #run so no inherited helper is consulted" do
      Dir.mktmpdir do |dir|
        repo_with_helper(dir)

        helpers = described_class.new.run("config", "--get-all", "credential.helper", chdir: dir).lines.map(&:chomp)

        expect(helpers.last).to eq("")
      end
    end

    it "resets the helper list for #capture too" do
      Dir.mktmpdir do |dir|
        repo_with_helper(dir)

        capture = described_class.new.capture("config", "--get-all", "credential.helper", chdir: dir)

        expect(capture.stdout.lines.map(&:chomp).last).to eq("")
      end
    end
  end

  it "honors chdir" do
    Dir.mktmpdir do |dir|
      described_class.new.run("init", chdir: dir)
      expect(File.directory?(File.join(dir, ".git"))).to be true
    end
  end

  it "passes stdin through ProcessRunner" do
    output = described_class.new.run("hash-object", "--stdin", stdin_data: "hello\n")
    expect(output.strip).to match(/\A[0-9a-f]{40}\z/)
  end

  it "captures separate output and preserves expected non-zero statuses" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "new.txt"), "new\n")
      capture = described_class.new.capture("diff", "--no-index", "--", "/dev/null", "new.txt", chdir: dir)

      expect(capture.result.exit_status).to eq(1)
      expect(capture.stdout).to include("+new")
      expect(capture.stderr).to eq("")
    end
  end

  it "passes an explicitly configured workflow through to ProcessRunner" do
    workflow = Workflow.create!(job: Factories.job_record, trigger_kind: "initial", state: "running")
    result = ProcessRunner::Result.new(
      exit_status: 0,
      timed_out: false,
      stopped: false,
      silent_timed_out: false,
      operator_killed: false,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
    runner = instance_double(ProcessRunner, run: result)

    expect(ProcessRunner).to receive(:new).with(hash_including(workflow: workflow)).and_return(runner)

    described_class.new(workflow: workflow).run("--version", chdir: WorkflowWorkspace.data_root.join("workflows").to_s)
  end

  it "declares git remote commands with the git_fetch network profile" do
    result = ProcessRunner::Result.new(
      exit_status: 0,
      timed_out: false,
      stopped: false,
      silent_timed_out: false,
      operator_killed: false,
      aliveness_failed: false,
      duration_s: 0.1,
      spawned_process_id: nil
    )
    runner = instance_double(ProcessRunner, run: result)

    expect(ProcessRunner).to receive(:new).with(hash_including(network: "git_fetch")).and_return(runner)

    described_class.new.run("fetch", "https://github.com/acme/widgets.git", "main")
  end

  describe ".redact" do
    it "redacts the token in an x-access-token URL" do
      input = "git fetch https://x-access-token:github_pat_11ABC123XYZ@github.com/owner/repo.git"
      expect(described_class.redact(input)).to eq(
        "git fetch https://x-access-token:[REDACTED]@github.com/owner/repo.git"
      )
    end

    it "redacts ghp_-prefixed tokens too (older PATs)" do
      input = "fatal: unable to access 'https://x-access-token:ghp_secret@github.com/o/r.git/'"
      expect(described_class.redact(input)).to include("[REDACTED]")
      expect(described_class.redact(input)).not_to include("ghp_secret")
    end

    it "redacts GitHub App installation tokens in authenticated URLs" do
      input = "git ls-remote https://x-access-token:ghs_currentappsecret@github.com/o/r.git refs/heads/main"
      expect(described_class.redact(input)).to eq(
        "git ls-remote https://x-access-token:[REDACTED]@github.com/o/r.git refs/heads/main"
      )
    end

    it "redacts nonstandard GitHub userinfo credentials" do
      input = "git clone https://oauth2:secret-token-value@github.com/o/r.git"
      expect(described_class.redact(input)).to eq(
        "git clone https://oauth2:[REDACTED]@github.com/o/r.git"
      )
    end

    it "leaves non-auth URLs and other strings alone" do
      expect(described_class.redact("https://github.com/foo/bar.git")).to eq("https://github.com/foo/bar.git")
      expect(described_class.redact("nothing to see here")).to eq("nothing to see here")
    end
  end

  describe ".ignorable_output_line?" do
    it "ignores macOS temp-dir warnings that git can emit in sandboxed processes" do
      line = "git: warning: confstr() failed with code 5: couldn't get path of DARWIN_USER_TEMP_DIR; using /tmp instead\n"

      expect(described_class.ignorable_output_line?(line)).to eq(true)
    end

    it "keeps real git warnings and fatal messages" do
      expect(described_class.ignorable_output_line?("warning: refname 'main' is ambiguous\n")).to eq(false)
      expect(described_class.ignorable_output_line?("fatal: couldn't find remote ref refs/heads/feature\n")).to eq(false)
    end
  end

  describe "GitError redaction (defense in depth)" do
    it "scrubs the token from the stored command + the exception message" do
      auth_url = "https://x-access-token:github_pat_AAA111@github.com/o/r.git"
      err = GitRunner::GitError.new([ "fetch", auth_url, "+refs/heads/*:refs/heads/*" ], 128, "")
      expect(err.command).to include(/\[REDACTED\]/)
      expect(err.message).to include("[REDACTED]")
      expect(err.command).not_to include(/github_pat_AAA111/)
      expect(err.message).not_to include("github_pat_AAA111")
    end

    it "scrubs the token from captured stderr/stdout (git prints the URL on network errors)" do
      err = GitRunner::GitError.new(
        [ "fetch" ], 128,
        "fatal: unable to access 'https://x-access-token:ghp_oops@github.com/o/r.git/': Could not resolve host"
      )
      expect(err.output).to include("[REDACTED]")
      expect(err.output).not_to include("ghp_oops")
    end
  end

  describe "GitError.message includes the captured output tail" do
    it "appends the output tail so callers' rescue StandardError logs see what git said" do
      err = GitRunner::GitError.new(
        [ "diff", "main...HEAD" ], 128,
        "fatal: ambiguous argument 'main...HEAD': unknown revision or path not in the working tree.\nUse '--' to separate paths from revisions, like this:\n'git <command> [<revision>...] -- [<file>...]'"
      )
      expect(err.message).to include("git diff main...HEAD exited 128")
      expect(err.message).to include("fatal: ambiguous argument 'main...HEAD'")
    end

    it "tails to a fixed limit so very large outputs don't blow up logging" do
      huge = "x" * (GitRunner::GitError::OUTPUT_TAIL_LIMIT * 5)
      err = GitRunner::GitError.new([ "diff" ], 128, huge)
      tail = err.message.split("\n", 2).last
      expect(tail.length).to be <= GitRunner::GitError::OUTPUT_TAIL_LIMIT + 5
      expect(tail).to start_with("...")
    end

    it "skips the tail when output is empty" do
      err = GitRunner::GitError.new([ "diff" ], 128, "")
      expect(err.message).to eq("git diff exited 128")
    end
  end

  describe "streaming redaction" do
    it "redacts tokens that git echoes into stderr/stdout before they reach log_sink" do
      lines = []
      runner = described_class.new(log_sink: ->(l) { lines << l })
      auth_url_with_garbage_path = "https://x-access-token:github_pat_BBB@github.com/this-repo/does-not-exist-12345.git"
      expect {
        runner.run("ls-remote", auth_url_with_garbage_path)
      }.to raise_error(GitRunner::GitError)
      combined = lines.join
      expect(combined).not_to include("github_pat_BBB"), "log_sink received an unredacted token: #{combined.inspect}"
    end

    it "normalizes binary-tagged UTF-8 output before it reaches log_sink" do
      result = ProcessRunner::Result.new(
        exit_status: 0,
        timed_out: false,
        stopped: false,
        silent_timed_out: false,
        operator_killed: false,
        aliveness_failed: false,
        duration_s: 0.1,
        spawned_process_id: nil
      )
      allow(ProcessRunner).to receive(:new) do |on_output_line:, **|
        on_output_line.call("● git output\n".b)
        instance_double(ProcessRunner, run: result)
      end

      lines = []
      output = described_class.new(log_sink: ->(line) { lines << line }).run("status")

      expect(output).to eq("● git output\n")
      expect(output.encoding).to eq(Encoding::UTF_8)
      expect(lines).to eq([ "● git output\n" ])
      expect(lines.first.encoding).to eq(Encoding::UTF_8)
    end
  end

  describe "#configure_author" do
    it "sets local user.name and user.email from the identity" do
      git = described_class.new
      allow(git).to receive(:run)
      identity = instance_double("BotIdentity", git_name: "Syrus", git_email: "syrus@noreply.invalid")

      git.configure_author(identity, chdir: "/tmp/checkout")

      expect(git).to have_received(:run).with("config", "--local", "user.name", "Syrus", chdir: "/tmp/checkout")
      expect(git).to have_received(:run).with("config", "--local", "user.email", "syrus@noreply.invalid", chdir: "/tmp/checkout")
    end
  end
end
