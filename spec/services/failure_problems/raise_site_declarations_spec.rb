require "rails_helper"

# Raise sites that know why they failed declare it as a Problem with structured
# provenance, so nothing downstream has to read the message. Each example drives
# the declaring object the way its raise site builds it and asserts the Problem
# and its provenance; the steps' own specs assert the Problem on the failure
# they raise.
RSpec.describe "Problems declared at their raise sites" do
  describe "WorkflowWorkspace::RequiredBranchUnavailable" do
    it "declares required_commit_unavailable with the branch and the SHA that could not be found" do
      error = WorkflowWorkspace::RequiredBranchUnavailable.new(
        "commit missing", problem_code: :required_commit_unavailable,
                          evidence: { branch: "syrus/merge-train-1", expected_sha: "abc123" }
      )

      problem = FailureProblems.for_exception(error)

      expect(problem.code).to eq("required_commit_unavailable")
      expect(problem.provenance).to eq("structured")
      expect(problem.evidence).to eq(branch: "syrus/merge-train-1", expected_sha: "abc123")
    end

    it "declares base_branch_missing for a required branch the remote lacks" do
      error = WorkflowWorkspace::RequiredBranchUnavailable.new(
        "not on the remote", problem_code: :base_branch_missing,
                             evidence: { branch: "syrus/merge-train-1", repository: "acme/widgets" }
      )

      expect(FailureProblems.for_exception(error)).to eq(
        Problem[:base_branch_missing, evidence: { branch: "syrus/merge-train-1", repository: "acme/widgets" }]
      )
    end

    it "declares nothing when the site did not claim to know" do
      expect(FailureProblems.for_exception(WorkflowWorkspace::RequiredBranchUnavailable.new("wrong branch"))).to be_nil
    end
  end

  describe "WorkflowWorkspace::MissingRemoteBranch" do
    it "stays a GitError and declares base_branch_missing, not a text-matched git_ref_missing" do
      error = WorkflowWorkspace::MissingRemoteBranch.new(
        [ "ls-remote", "--heads", "origin", "refs/heads/main" ], 2, "couldn't find remote ref main",
        branch: "main", repository_slug: "acme/widgets"
      )

      problem = FailureProblems.for_exception(error)

      expect(error).to be_a(GitRunner::GitError)
      expect(error.kind).to eq(:missing_ref)
      expect(problem.code).to eq("base_branch_missing")
      expect(problem.provenance).to eq("structured")
      expect(problem.evidence).to eq(branch: "main", repository: "acme/widgets")
    end
  end

  describe "AgentProviders::ConfigurationError" do
    it "declares the provider's own code with its evidence" do
      error = AgentProviders::ConfigurationError.new(
        "login refresh is busy", problem_code: :codex_login_refresh_busy, evidence: { lock_wait_seconds: 1800 }
      )

      problem = FailureProblems.for_exception(error)

      expect(problem.code).to eq("codex_login_refresh_busy")
      expect(problem.provenance).to eq("structured")
      expect(problem.retryable?).to be(true)
      expect(problem.evidence).to eq(lock_wait_seconds: 1800)
    end

    it "declares nothing for a code the host does not list, or for none" do
      expect(FailureProblems.for_exception(AgentProviders::ConfigurationError.new("x", problem_code: :made_up))).to be_nil
      expect(FailureProblems.for_exception(AgentProviders::ConfigurationError.new("not configured"))).to be_nil
    end
  end

  describe "FailureProblems::Prepare" do
    it "reads a missing tool from the shell's exit status, not as a text guess" do
      problem = FailureProblems::Prepare.for(
        { "command" => "xcodegen generate", "exit_status" => 127, "output_tail" => "sh: 1: xcodegen: not found" }
      )

      expect(problem.code).to eq("worker_environment_missing")
      expect(problem.provenance).to eq("structured")
    end

    it "keeps a missing-tool message without that status marked as a text fallback" do
      problem = FailureProblems::Prepare.for(
        { "command" => "xcodegen generate", "exit_status" => 1, "output_tail" => "sh: 1: xcodegen: not found" }
      )

      expect(problem.code).to eq("worker_environment_missing")
      expect(problem.provenance).to eq("text_fallback")
    end
  end

  describe "WorkflowSourceSnapshots::RefPublisher" do
    it "decides transience from the git adapter's Problem, not from the message" do
      run = Factories.run
      git = GitRunner.new
      sleeper = class_double(Kernel, sleep: nil)
      allow(GithubAuthenticatedGit).to receive(:run) { |**_, &block| block.call("https://example.test/repo.git") }
      allow(git).to receive(:run).with("ls-remote", any_args).and_return("")
      publish = lambda do
        WorkflowSourceSnapshots::RefPublisher.publish!(run:, workspace: WorkflowWorkspace.new(run.step.workflow),
          git:, sleeper:, source_sha: "a" * 40, remote_ref: "refs/syrus/test")
      end

      transient = GitRunner::GitError.new([ "push" ], 128, "opaque", kind: :transport_transient)
      permanent = GitRunner::GitError.new([ "push" ], 1, "opaque", kind: :auth_denied)
      unrelated = StandardError.new("connection reset by peer")
      failures = [ transient ]
      allow(git).to receive(:run).with("push", any_args) do
        raise failures.shift if failures.any?

        ""
      end

      expect(publish.call).to eq("refs/syrus/test")
      expect(sleeper).to have_received(:sleep).at_least(:once)
      failures << permanent
      expect { publish.call }.to raise_error(WorkflowSourceSnapshots::InfrastructureStateError) do |error|
        expect(error.cause).to equal(permanent)
      end
      failures << unrelated
      expect { publish.call }.to raise_error(StandardError) { |error| expect(error).to equal(unrelated) }
    end
  end
end
