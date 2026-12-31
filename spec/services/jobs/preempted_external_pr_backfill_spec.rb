require "rails_helper"

RSpec.describe Jobs::PreemptedExternalPrBackfill do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:logger) { ActiveSupport::Logger.new(nil) }

  def preempted_job(external_pr_number:)
    Factories.job(
      user: user,
      repository: repository,
      issue_number: external_pr_number,
      state: "closed",
      closure_reason: "preempted",
      external_pr_number: external_pr_number,
      finished_at: Time.current
    )
  end

  def service_for(responses)
    responses.each do |number, response|
      stub_request(:get, "https://api.github.com/repos/#{repository.slug}/pulls/#{number}")
        .to_return(body: response.to_json, headers: { "Content-Type" => "application/json" })
    end

    described_class.new(logger:)
  end

  it "reopens preempted issue Jobs whose external PR is still open" do
    job = preempted_job(external_pr_number: 9)
    # A recent closed response must not hide a PR that has since reopened.
    stub_const("GithubClient::ScopedCache::STORE", ActiveSupport::Cache::MemoryStore.new)
    url = "https://api.github.com/repos/#{repository.slug}/pulls/9"
    stub_request(:get, url).to_return(
      body: { state: "closed", merged: false }.to_json,
      headers: { "Content-Type" => "application/json", "Cache-Control" => "private, max-age=600", "ETag" => %("closed") }
    )
    expect(GithubClient.for(repository:, user:).pull_request(repository.slug, 9).state).to eq("closed")
    service = service_for(9 => { state: "open", merged: false })

    result = service.call

    expect(result.checked).to eq(1)
    expect(result.reopened).to eq(1)
    expect(job.reload).to be_implemented
    expect(job.closure_reason).to be_nil
    expect(job.finished_at).to be_nil
  end

  it "skips preempted Jobs when the external PR is already merged or closed" do
    merged = preempted_job(external_pr_number: 9)
    closed = preempted_job(external_pr_number: 10)
    service = service_for(
      9 => { state: "closed", merged: true },
      10 => { state: "closed", merged: false }
    )

    result = service.call

    expect(result.checked).to eq(2)
    expect(result.reopened).to eq(0)
    expect(result.skipped).to eq(2)
    expect(merged.reload).to be_closed
    expect(closed.reload).to be_closed
  end

  it "does not touch non-issue or non-preempted Jobs" do
    issue = preempted_job(external_pr_number: 9)
    Factories.job(user: user, repository: repository, kind: "external_pr", issue_number: nil, external_pr_number: 10, state: "implemented")
    Factories.job(user: user, repository: repository, issue_number: 11, state: "closed", closure_reason: "manual", external_pr_number: 11, finished_at: Time.current)
    service = service_for(9 => { state: "open", merged: false })

    result = service.call

    expect(result.checked).to eq(1)
    expect(issue.reload).to be_implemented
  end

  it "supports dry runs without reopening the Job" do
    job = preempted_job(external_pr_number: 9)
    service = service_for(9 => { state: "open", merged: false })

    result = service.call(dry_run: true)

    expect(result.reopened).to eq(1)
    expect(job.reload).to be_closed
  end
end
