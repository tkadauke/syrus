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
      publisher = WorkflowSourceSnapshots::RefPublisher.allocate

      transient = GitRunner::GitError.new([ "push" ], 128, "remote: fatal error in commit_refs_rules")
      permanent = GitRunner::GitError.new([ "push" ], 1, "remote: Permission denied (publickey)")
      unrelated = StandardError.new("connection reset by peer")

      expect(publisher.send(:transient?, transient)).to be(true)
      expect(publisher.send(:transient?, permanent)).to be(false)
      expect(publisher.send(:transient?, unrelated)).to be(false)
    end
  end
end
