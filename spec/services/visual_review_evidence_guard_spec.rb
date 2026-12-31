require "rails_helper"

RSpec.describe VisualReviewEvidenceGuard do
  let_it_be(:job) { Factories.job(issue_title: "Review chat", issue_body: "Review the /chats/1 route.") }

  def blocked_reason(page:, verdict: "approved", skip_reason: nil, job: self.job)
    described_class.blocked_evidence_reason(
      job: job,
      artifacts: [ { "page" => page } ],
      verdict: verdict,
      skip_reason: skip_reason
    )
  end

  it "flags a screenshot whose main document returned an error status" do
    expect(blocked_reason(page: { "path" => "/chats/1", "status" => 403 })).to include("error wall")
    expect(blocked_reason(page: { "path" => "/chats/1", "status" => 200 })).to be_nil
  end

  it "flags a screenshot at an auth path" do
    expect(blocked_reason(page: { "path" => "/session/new", "status" => 200 })).to include("authentication")
  end

  it "ignores wall-like words in the page title" do
    page = { "path" => "/chats/1", "status" => 200, "title" => "Sign in required - page not found" }

    expect(blocked_reason(page: page)).to be_nil
  end

  it "does not fall back to the agent's artifact title" do
    reason = described_class.blocked_evidence_reason(
      job: job, verdict: "approved",
      artifacts: [ { "title" => "Login button restyle", "page" => { "path" => "/chats/1" } } ]
    )

    expect(reason).to be_nil
  end

  it "does not flag a login-page screenshot when the change under review is the login page" do
    login_job = Factories.job(issue_title: "Restyle the login page", issue_body: "Restyle /login.")

    expect(blocked_reason(page: { "path" => "/login", "title" => "Sign in", "status" => 200 }, job: login_job)).to be_nil
  end

  it "holds automation only for an environment_blocked skip" do
    reason = described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "skipped", skip_reason: "environment_blocked")

    expect(reason).to include("preview environment was blocked")
  end

  it "does not read the critique of a skipped review" do
    %w[not_ui_relevant other].each do |skip_reason|
      expect(described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "skipped", skip_reason: skip_reason)).to be_nil
    end
    expect(described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "skipped")).to be_nil
  end

  # Regression: an approval with no screenshot at all recorded no warning,
  # although an approval whose screenshots all show a login or error wall
  # does. The operator could not tell an unexercised approval from a real one.
  it "flags an approval that captured no screenshot" do
    reason = described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "approved")

    expect(reason).to include("without capturing any screenshot")
  end

  it "does not flag a needs-work verdict without screenshots" do
    reason = described_class.blocked_evidence_reason(job: job, artifacts: [], verdict: "needs_work")

    expect(reason).to be_nil
  end
end
