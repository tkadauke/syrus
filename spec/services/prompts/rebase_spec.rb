require "rails_helper"

RSpec.describe Prompts::Rebase do
  it "names the PR, the branch, and the base in the prompt" do
    out = described_class.new(
      repo_slug: "acme/widgets",
      branch_name: "syrus/issue-42-1",
      base_branch: "main",
      pr_number: 7
    ).to_s

    expect(out).to include("acme/widgets#7")
    expect(out).to include("syrus/issue-42-1")
    expect(out).to include("main")
  end

  it "tells the agent to rebase, not to make functional changes, and not to push (Syrus does that)" do
    out = described_class.new(repo_slug: "acme/widgets", branch_name: "b", base_branch: "main", pr_number: 1).to_s

    # Branch names live in the context paragraph; rebase instruction uses
    # a generic placeholder in the skill file — the agent substitutes from context.
    expect(out).to include("main")
    expect(out).to match(/git rebase/)
    expect(out).to match(/Do NOT make functional changes/i)
    expect(out).to match(/force-push/)
  end

  # Regression: the prompt ordered `git fetch origin <base>`, which an agent
  # without GitHub credentials cannot do on a private repository, and an agent
  # that followed it literally blocked a stack rebase instead of rebasing.
  it "tells the agent the base is already fetched and not to fetch it" do
    out = described_class.new(repo_slug: "acme/widgets", branch_name: "b", base_branch: "main", pr_number: 1).to_s

    expect(out).to include("Do not fetch. Syrus has already fetched the latest base")
    expect(out).not_to include("Run `git fetch origin")
  end

  it "tells the agent to abort rather than push a half-rebased branch" do
    out = described_class.new(repo_slug: "x/y", branch_name: "b", base_branch: "main", pr_number: 1).to_s
    expect(out).to match(/git rebase --abort/)
  end

  it "describes unpublished branchless work without rendering a blank PR" do
    prompt = described_class.new(repo_slug: "owner/repo", branch_name: "syrus/direct-42", base_branch: "main", pr_number: nil).to_s
    expect(prompt).to include("unpublished work on branch `syrus/direct-42`")
    expect(prompt).not_to include("owner/repo#`")
  end


  it "preserves the former-parent patch boundary for a detach conflict" do
    prompt = described_class.new(
      repo_slug: "owner/repo", branch_name: "child", base_branch: "main", pr_number: 7,
      old_base_sha: "a" * 40
    ).to_s

    expect(prompt).to include("git rebase --onto origin/main #{'a' * 40}")
    expect(prompt).to include("do not replay the former parent's commits")
    expect(prompt).to match(/must not be replaced with an\s+ordinary rebase/)
  end
end
