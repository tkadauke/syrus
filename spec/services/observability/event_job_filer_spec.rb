require "rails_helper"

RSpec.describe Observability::EventJobFiler do
  let_it_be(:user) { Factories.user }

  before do
    AppSetting.current.update!(report_issue_repo_slug: "operator/syrus")
  end

  def enable_github_filing
    user.update!(github_token: "ghp_test")
    stub_request(:post, "https://api.github.com/repos/operator/syrus/issues")
      .to_return_json(status: 201, body: { number: 1, html_url: "https://github.example/operator/syrus/issues/1" })
  end

  def browser_error
    BrowserErrorEvent.record!(
      user: user,
      payload: {
        "fingerprint" => "github-fallback",
        "message" => "undefined is not an object",
        "path" => "/jobs/3188"
      }
    )
  end

  it "returns the existing GitHub issue when the same event is filed twice" do
    event = browser_error
    issue = enable_github_filing

    first = described_class.new(user: user, event_type: "browser_error", event_id: event.id).call
    second = described_class.new(user: user, event_type: "browser_error", event_id: event.id).call

    expect(first).to be_success
    expect(second).to be_success
    expect(second.issue_url).to eq(first.issue_url)
    expect(issue).to have_been_requested.once
    expect(ObservabilityEventFiling.sole).to have_attributes(
      event_type: "browser_error",
      event_id: event.id,
      issue_url: first.issue_url,
      mode: "github_issue"
    )
  end

  it "retries an unfiled claim when routing fails" do
    event = browser_error
    failed = described_class.new(user: user, event_type: "browser_error", event_id: event.id).call
    issue = enable_github_filing
    retried = described_class.new(user: user, event_type: "browser_error", event_id: event.id).call

    expect(failed).not_to be_success
    expect(failed.error_code).to eq("github_token_required")
    expect(retried).to be_success
    expect(retried.issue_url).to eq("https://github.example/operator/syrus/issues/1")
    expect(issue).to have_been_requested.once
    expect(ObservabilityEventFiling.sole.issue_url).to eq(retried.issue_url)
  end
end
