require "rails_helper"

RSpec.describe Prompts::SecurityReview do
  it "renders security concerns, context, prior findings, criteria, and the submission tool" do
    issue = Struct.new(:title, :body).new("Secure endpoint", "Add an endpoint")
    prompt = described_class.new(
      issue: issue, diff: "diff --git a/app.rb b/app.rb\n", base_ref: "main",
      prior_findings: [ { "iteration" => 1, "verdict" => "needs_work", "critique" => "Missing authorization" } ],
      criteria: [ "Check tenant boundaries" ], workflow_kind: "pr_comment", feedback_context: "review note"
    ).to_s

    expect(prompt).to include("authentication and authorization", "Missing authorization", "Check tenant boundaries", "review note", "submit_security_review")
  end

  # Codex declined reviews worded as a hunt for exploitable weaknesses,
  # answering that it would not do vulnerability discovery, and never
  # submitted a verdict. The task is framed as the maintainers' own
  # pre-merge review of their change.
  it "frames the review as the maintainers' defensive review of their own change" do
    prompt = described_class.new(
      issue: Struct.new(:title, :body).new("Secure endpoint", "Add an endpoint"),
      diff: "diff --git a/app.rb b/app.rb\n", base_ref: "main", prior_findings: [], criteria: []
    ).to_s

    expect(prompt).to include("defensive code review", "before it merges")
    expect(prompt).not_to match(/exploitable weaknesses|vulnerability discovery/i)
  end
end
