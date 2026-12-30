require "rails_helper"
require "tmpdir"

RSpec.describe GitFailureDiagnosis do
  let(:root) { Pathname.new(Dir.mktmpdir("git-failure-diagnosis")) }
  let(:git) { GitRunner.new }
  let(:remote) { root.join("remote.git") }
  let(:work) { root.join("work") }

  after { FileUtils.rm_rf(root.to_s) }

  def sh(*args, chdir: root)
    out, status = Open3.capture2e("git", "-c", "user.name=t", "-c", "user.email=t@example.test", *args, chdir: chdir.to_s)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out
  end

  def commit(file, content, dir: work)
    File.write(dir.join(file), content)
    sh("add", file, chdir: dir)
    sh("commit", "-qm", "edit #{file}", chdir: dir)
  end

  before do
    sh("init", "-q", "--bare", "-b", "main", remote.to_s)
    sh("clone", "-q", remote.to_s, work.to_s)
    sh("checkout", "-q", "-b", "main", chdir: work)
    # GitRunner starts git with a cleared environment, so identity must be repo-local.
    sh("config", "user.name", "t", chdir: work)
    sh("config", "user.email", "t@example.test", chdir: work)
    commit("a.txt", "one\n")
    sh("push", "-q", "origin", "main", chdir: work)
  end

  def error_for(*args, chdir: work, env: {})
    git.run(*args, chdir: chdir, env: env)
    nil
  rescue GitRunner::GitError => e
    e
  end

  it "names an unmerged index a conflict whatever the output says" do
    sh("checkout", "-q", "-b", "topic", chdir: work)
    commit("a.txt", "topic\n")
    sh("checkout", "-q", "main", chdir: work)
    commit("a.txt", "main\n")

    error = error_for("merge", "topic")

    expect(error.kind).to eq(:conflict)
  end

  # Regression: a failed merge whose output mentions CONFLICT but leaves no
  # unmerged paths (here, a refused merge of an unrelated name) is not one.
  it "does not call a failed merge a conflict because its output says CONFLICT" do
    error = error_for("merge", "no-such-branch-CONFLICT (content)")

    expect(error.kind).to be_nil
  end

  it "names a missing remote ref from ls-remote's exit status" do
    error = error_for("fetch", remote.to_s, "refs/heads/nope")

    expect(error.kind).to eq(:ref_missing)
    expect(error.missing_ref).to eq("refs/heads/nope")
  end

  it "names an ls-remote --exit-code miss a missing ref" do
    error = error_for("ls-remote", "--exit-code", remote.to_s, "refs/heads/nope")

    expect(error.kind).to eq(:ref_missing)
  end

  it "names a rejected push whose remote branch is ahead a rejected push" do
    other = root.join("other")
    sh("clone", "-q", remote.to_s, other.to_s)
    commit("b.txt", "other\n", dir: other)
    sh("push", "-q", "origin", "main", chdir: other)
    commit("c.txt", "mine\n")

    error = error_for("push", "origin", "HEAD:refs/heads/main")

    expect(error.kind).to eq(:push_rejected)
  end

  it "does not call a hook-style push rejection diverged when the remote is behind" do
    File.write(remote.join("hooks", "pre-receive"), "#!/bin/sh\necho 'remote: CONFLICT (content): non-fast-forward' >&2\nexit 1\n")
    FileUtils.chmod(0o755, remote.join("hooks", "pre-receive"))
    commit("c.txt", "mine\n")

    error = error_for("push", "origin", "HEAD:refs/heads/main")

    expect(error.exit_status).to eq(1)
    expect(error.kind).to be_nil
  end

  it "treats a clone destination that kept a commit as an interrupted checkout" do
    dest = root.join("kept")
    sh("clone", "-q", remote.to_s, dest.to_s)
    diagnosis = described_class.call(
      git: git, args: [ "clone", remote.to_s, dest.to_s ], exit_status: 128, dest_preexisting: false
    )

    expect(diagnosis.kind).to eq(:checkout_failed)
  end

  it "does not attribute a pre-existing repository at the destination to the clone" do
    dest = root.join("kept")
    sh("clone", "-q", remote.to_s, dest.to_s)
    diagnosis = described_class.call(
      git: git, args: [ "clone", remote.to_s, dest.to_s ], exit_status: 128, dest_preexisting: true
    )

    expect(diagnosis.kind).not_to eq(:checkout_failed)
  end

  it "records no clone checkout failure when the destination was removed by the failed clone" do
    error = error_for("clone", "--branch", "nope", remote.to_s, root.join("fresh").to_s, chdir: root)

    expect(error.kind).to eq(:ref_missing)
    expect(error.clone_checkout_failed?).to be(false)
  end

  describe "hosted endpoints" do
    let(:url) { "https://x-access-token:tok@example.test/acme/widgets.git" }
    let(:statuses) { [] }

    before do
      probed = statuses
      described_class.http_probe = ->(request_url, headers:, userinfo:) do
        probed << { url: request_url, headers: headers, userinfo: userinfo }
        probed.last[:status]
      end
    end

    after { described_class.http_probe = nil }

    def process_result(status)
      ProcessRunner::Result.new(exit_status: status, timed_out: false, stopped: false, silent_timed_out: false,
                                operator_killed: false, aliveness_failed: false, duration_s: 0.1, spawned_process_id: nil)
    end

    def diagnose(status, args: [ "fetch", url, "refs/heads/main" ], exit_status: 128, env: {})
      described_class.http_probe = ->(request_url, headers:, userinfo:) do
        statuses << { url: request_url, headers: headers, userinfo: userinfo }
        status
      end
      allow(git).to receive(:capture).and_wrap_original do |original, *capture_args, **opts|
        if capture_args.first == "ls-remote"
          ProcessRunner::CaptureResult.new(
            result: process_result(128),
            stdout: "", stderr: "", stdout_truncated: false, stderr_truncated: false
          )
        else
          original.call(*capture_args, **opts)
        end
      end
      described_class.call(git: git, args: args, exit_status: exit_status, env: env)
    end

    it "names a 401 from the endpoint refused credentials, probing it with the same credential" do
      expect(diagnose(401).kind).to eq(:auth_denied)
      expect(statuses.first).to include(
        url: "https://example.test/acme/widgets.git/info/refs?service=git-upload-pack",
        userinfo: [ "x-access-token", "tok" ]
      )
    end

    it "probes the receive-pack service for a push" do
      diagnose(403, args: [ "push", url, "HEAD:refs/heads/main" ])

      expect(statuses.first[:url]).to end_with("service=git-receive-pack")
    end

    it "keeps a push refusal permanent when the read probe succeeds" do
      allow(git).to receive(:capture).and_return(
        ProcessRunner::CaptureResult.new(
          result: process_result(0),
          stdout: "abc123\tHEAD\n", stderr: "", stdout_truncated: false, stderr_truncated: false
        )
      )
      described_class.http_probe = ->(request_url, headers:, userinfo:) do
        statuses << { url: request_url, headers: headers, userinfo: userinfo }
        403
      end

      diagnosis = described_class.call(
        git: git, args: [ "push", url, "HEAD:refs/heads/main" ], exit_status: 128
      )
      error = GitRunner::GitError.new([ "push", url ], 128, "", kind: diagnosis.kind)

      expect(diagnosis.kind).to eq(:auth_denied)
      expect(statuses.first[:url]).to end_with("service=git-receive-pack")
      expect(GitPushResult.classify(error).kind).to eq(:failed)
    end

    # Regression: a server-side 5xx push rejection exits 1 with the remote not
    # ahead; it must still be probed and called transient, not left unclassified.
    it "probes an exit-1 push that is not a non-fast-forward and names a 5xx transient" do
      result = diagnose(503, args: [ "push", url, "HEAD:refs/heads/main" ], exit_status: 1)

      expect(result.kind).to eq(:transport_transient)
      expect(statuses.first[:url]).to end_with("service=git-receive-pack")
    end

    it "sends an extraHeader credential along" do
      env = { "GIT_CONFIG_COUNT" => "1", "GIT_CONFIG_KEY_0" => "http.extraHeader", "GIT_CONFIG_VALUE_0" => "Authorization: Bearer abc" }
      diagnose(401, env: env)

      expect(statuses.first[:headers]).to eq("Authorization" => "Bearer abc")
    end

    it "names an unreachable endpoint or a 5xx transient" do
      expect(diagnose(:unreachable).kind).to eq(:transport_transient)
      expect(diagnose(502).kind).to eq(:transport_transient)
    end

    # Regression: output saying "Repository not found" / "Permission denied"
    # decided the answer; only the endpoint's own status does now.
    it "does not call a failure auth_denied when the endpoint accepts the credential" do
      expect(diagnose(200).kind).to be_nil
    end
  end
end
