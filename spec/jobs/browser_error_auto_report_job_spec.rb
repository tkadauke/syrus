require "rails_helper"

RSpec.describe BrowserErrorAutoReportJob do
  let_it_be(:user) { Factories.user }

  def set_feature(enabled)
    Feature.find_or_create_by!(slug: "browser_error_auto_reports") do |feature|
      feature.category = "Operations"
      feature.name = "Browser error auto reports"
    end.update!(enabled: enabled)
    Feature.clear_enabled_cache!("browser_error_auto_reports")
  end

  def browser_error(fingerprint: "abc123", revision: "sha-one")
    BrowserErrorEvent.create!(
      user: user,
      occurred_at: Time.current,
      app_revision: revision,
      fingerprint: fingerprint,
      name: "TypeError",
      message: "undefined is not an object (evaluating 'n.map')",
      stack: "at JobDetails.tsx:42",
      component_stack: "JobDetails",
      path: "/jobs/3188",
      route_id: "job",
      route_params: { "id" => "3188" },
      url: "https://syrus.example/jobs/3188"
    )
  end

  it "does nothing when the feature is disabled" do
    set_feature(false)
    event = browser_error

    described_class.perform_now(event.id)

    expect(BrowserErrorAutoReport.count).to eq(0)
  end

  it "files one bug report when enabled" do
    set_feature(true)
    event = browser_error
    owner, name = AppSetting.report_issue_repo_slug.split("/")
    repository = Factories.repository(user: user, owner: owner, name: name)
    # The routing context contains structured diagnostics that the Markdown
    # formatter does not preserve in the filed Job.
    contexts = []
    allow_any_instance_of(BugReports::Router).to receive(:call).and_wrap_original do |original, **attributes|
      contexts << attributes.fetch(:context)
      original.call(**attributes)
    end

    described_class.perform_now(event.id)

    report = BrowserErrorAutoReport.sole
    expect(report).to be_reported
    expect(report.job).to have_attributes(
      repository: repository, user: user,
      issue_title: include("Fix browser error: undefined is not an object"),
      issue_body: include("Browser error event: ##{event.id}", "Full browser error payload:", "\"route_params\":")
    )
    expect(contexts).to include(
      include(
        source: "event_job_filer",
        event_type: "browser_error",
        event_id: event.id,
        event_payload: include(route_params: { "id" => "3188" })
      )
    )
  end

  it "does not file duplicate reports for the same fingerprint and revision" do
    set_feature(true)
    first = browser_error
    second = browser_error
    user.update!(github_token: "ghp_test")
    issue_url = "https://github.example/issues/1"
    request = stub_request(:post, "https://api.github.com/repos/#{AppSetting.report_issue_repo_slug}/issues")
      .to_return(status: 201, headers: { "Content-Type" => "application/json" }, body: { html_url: issue_url }.to_json)

    described_class.perform_now(first.id)
    described_class.perform_now(second.id)

    expect(BrowserErrorAutoReport.sole.issue_url).to eq(issue_url)
    expect(request).to have_been_requested.once
  end

  it "records a failed report claim when routing fails" do
    set_feature(true)
    event = browser_error
    failure = BugReports::Router.new(user: user).call(title: event.name, description: event.message)
    expect(failure.error_code).to eq("github_token_required")

    described_class.perform_now(event.id)

    report = BrowserErrorAutoReport.sole
    expect(report).to be_failed
    expect(report.error_message).to eq(failure.error_message)
  end
end
