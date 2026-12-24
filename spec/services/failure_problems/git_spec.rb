require "rails_helper"

RSpec.describe FailureProblems::Git do
  def git_error(command, exit_status, output, **options)
    GitRunner::GitError.new(command, exit_status, output, **options)
  end

  def classify(...) = described_class.for(git_error(...))

  it "declares a transport kind a retryable transport failure" do
    problem = classify(%w[fetch origin main], 128, "fatal: early EOF\nfatal: fetch-pack: invalid index-pack output\n",
                       kind: :transport_transient)

    expect(problem.code).to eq("git_transport_transient")
    expect(problem).to be_retryable
    expect(problem.evidence[:transport_error]).to include("invalid index-pack output")
  end

  it "declares a rejected push a diverged branch" do
    problem = classify(%w[push origin HEAD:refs/heads/feature], 1, "", kind: :push_rejected)

    expect(problem.code).to eq("branch_diverged")
    expect(problem).not_to be_retryable
  end

  it "declares a conflict non-retryable" do
    problem = classify(%w[rebase main], 1, "", kind: :conflict)

    expect(problem.code).to eq("git_conflict")
    expect(problem).not_to be_retryable
  end

  it "declares a missing remote ref non-retryable and names it" do
    problem = classify(%w[fetch origin refs/heads/syrus/direct-1], 128, "", kind: :ref_missing,
                       missing_ref: "refs/heads/syrus/direct-1")

    expect(problem.code).to eq("git_ref_missing")
    expect(problem.evidence[:ref]).to eq("refs/heads/syrus/direct-1")
  end

  it "declares refused credentials non-retryable" do
    problem = classify(%w[fetch origin], 128, "", kind: :auth_denied)

    expect(problem.code).to eq("git_auth_denied")
    expect(problem).not_to be_retryable
  end

  # Regression: server-sent `remote:` lines and git's own wording used to be
  # read for the answer, so a hook message naming a conflict, a permission, a
  # missing repository or a bad revision made a failure permanent.
  {
    "a hook line naming a conflict" => "remote: pre-receive hook declined\nremote: CONFLICT (content): Merge conflict in db/schema.rb",
    "a hook line naming a denied permission" => "remote: Permission denied by policy bot\n ! [remote rejected] HEAD -> main (pre-receive hook declined)",
    "a just-minted token that has not propagated" => "remote: Repository not found.\nfatal: repository 'https://github.com/acme/widgets.git/' not found",
    "an ambiguous argument" => "fatal: ambiguous argument 'origin/main': unknown revision or path not in the working tree.",
    "a pathspec mismatch" => "error: pathspec 'feature' did not match any file(s) known to git",
    "a connection reset" => "error: RPC failed; curl 92 HTTP/2 stream 5 was not closed cleanly: CANCEL (err 8)\nfatal: early EOF"
  }.each do |example, output|
    it "makes no claim from output text alone: #{example}" do
      expect(classify(%w[push origin HEAD:refs/heads/feature], 1, output)).to be_nil
      expect(classify(%w[fetch origin feature], 128, output)).to be_nil
    end
  end

  it "makes no claim about a failure nothing established" do
    expect(classify(%w[merge-base --is-ancestor a b], 1, "")).to be_nil
    expect(classify(%w[commit -m x], 1, "fatal: unable to write new index file")).to be_nil
  end

  it "does not read git's wording to declare an empty commit" do
    expect(classify(%w[commit -m x], 1, "nothing to commit, working tree clean")).to be_nil
    expect(classify(%w[commit --amend], 1, "The previous cherry-pick is now empty... would make it empty")).to be_nil
  end

  describe "GitError#kind" do
    it "carries the kind decided where the command failed" do
      expect(git_error(%w[fetch], 128, "opaque", kind: :transport_transient).kind).to eq(:transport_transient)
      expect(git_error(%w[push], 1, "opaque", kind: :auth_denied).kind).to eq(:auth_denied)
      expect(git_error(%w[show], 128, "opaque", kind: :ref_missing).kind).to eq(:ref_missing)
      expect(git_error(%w[show], 1, "weird").kind).to be_nil
    end

    it "declares from the carried kind, structured when the raising site declared it" do
      error = GitRunner::GitError.new(%w[ls-remote], 2, "no head", kind: :ref_missing)
      problem = described_class.for(error)

      expect(problem.code).to eq("git_ref_missing")
      expect(problem.provenance).to eq("structured")
    end

    it "declares nothing when no structured diagnosis was established" do
      expect(classify(%w[show], 1, "weird")).to be_nil
    end
  end
end
