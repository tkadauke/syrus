require "rails_helper"

RSpec.describe VisualReviewEvidenceGuard do
  let(:job) { Factories.job(issue_title: "Review chat", issue_body: "Review the /chats/1 route.") }

  def blocked_reason(text:, verdict: "approved", critique: "Looks good.")
    described_class.blocked_evidence_reason(
      job: job,
      artifacts: [ { "text" => text, "page" => { "path" => "/chats/1" } } ],
      verdict: verdict,
      critique: critique
    )
  end

  it "recognizes provider-specific credentials walls" do
    expect(blocked_reason(text: "Codex credentials are required.")).to include("credentials")
    expect(blocked_reason(text: "Gemini credentials needed to continue.")).to include("credentials")
  end

  it "does not classify ordinary provider content as blocked evidence" do
    expect(blocked_reason(text: "Codex reviewed the responsive chat layout.")).to be_nil
  end

  it "recognizes a skipped review caused by an environment blocker without screenshots" do
    reason = described_class.blocked_evidence_reason(
      job: job,
      artifacts: [],
      verdict: "skipped",
      critique: "Could not reach the intended route because preview authentication was unavailable."
    )

    expect(reason).to include("preview environment was blocked")
  end

  it "recognizes blocker-first skipped reviews with missing provider credentials" do
    reason = described_class.blocked_evidence_reason(
      job: job,
      artifacts: [],
      verdict: "skipped",
      critique: "Blocked by missing Codex credentials."
    )

    expect(reason).to include("preview environment was blocked")
  end

  it "recognizes blocker-first skipped reviews with an unavailable preview" do
    reason = described_class.blocked_evidence_reason(
      job: job,
      artifacts: [],
      verdict: "skipped",
      critique: "Blocked because the preview is unavailable."
    )

    expect(reason).to include("preview environment was blocked")
  end

  it "does not classify a non-visual skipped review as an environment blocker" do
    reason = described_class.blocked_evidence_reason(
      job: job,
      artifacts: [],
      verdict: "skipped",
      critique: "This backend-only refactor has no visual surface."
    )

    expect(reason).to be_nil
  end

  # Regression: an approval with no screenshot at all recorded no warning,
  # although an approval whose screenshots all show a login or error wall
  # does. The operator could not tell an unexercised approval from a real one.
  it "flags an approval that captured no screenshot" do
    reason = described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "approved", critique: "Looks good.")

    expect(reason).to include("without capturing any screenshot")
  end

  it "does not flag a needs-work verdict without screenshots" do
    reason = described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "needs_work", critique: "The button is missing.")

    expect(reason).to be_nil
  end
end
