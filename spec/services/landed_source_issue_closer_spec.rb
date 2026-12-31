require "rails_helper"

RSpec.describe LandedSourceIssueCloser do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, issue_number: 42, kind: "issue") }
  let(:client) { GithubClient.for_user(user) }
  let(:issue_url) { "https://api.github.com/repos/#{repository.slug}/issues/42" }

  def stub_issue(state)
    stub_request(:get, issue_url).to_return(headers: { "Content-Type" => "application/json" }, body: { state: state }.to_json)
  end
  let(:log) { instance_double(Proc, call: nil) }

  it "comments on and closes an open source issue" do
    stub_issue("open")
    comment = stub_request(:post, "#{issue_url}/comments").with(body: { body: "Landed at abc123." })
    close = stub_request(:patch, issue_url).with(body: hash_including(state: "closed"))

    result = described_class.call(client: client, job: job, comment: "Landed at abc123.", log: log)

    expect(result).to eq(:closed)
    expect(comment).to have_been_requested
    expect(close).to have_been_requested
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "does nothing when the source issue is already closed" do
    stub_issue("closed")

    expect(described_class.call(client: client, job: job, comment: "Landed.", log: log)).to eq(:already_closed)
    expect(WebMock).not_to have_requested(:post, "#{issue_url}/comments")
    expect(WebMock).not_to have_requested(:patch, issue_url)
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "does not read or close an issue for a non-issue Job" do
    direct = Factories.job_record(user: user, repository: repository, issue_number: nil, kind: "direct")

    expect(described_class.call(client: client, job: direct, comment: "Landed.", log: log)).to eq(:ineligible)
    expect(WebMock).not_to have_requested(:get, %r{/issues/})
  end

  it "logs GitHub errors and returns failure without raising" do
    stub_issue("open")
    stub_request(:post, "#{issue_url}/comments")
    stub_request(:patch, issue_url).to_return(status: 500)

    expect(described_class.call(client: client, job: job, comment: "Landed.", log: log)).to eq(:failed)
    expect(log).to have_received(:call).with(a_string_including("could not close source issue #42"), kind: "system")
  end
end
