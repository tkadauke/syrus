require "rails_helper"

RSpec.describe LandedSourceIssueCloser do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:job) { Factories.job_record(user: user, repository: repository, issue_number: 42, kind: "issue") }
  let(:client) { instance_double(GithubClient) }
  let(:log) { instance_double(Proc, call: nil) }

  it "comments on and closes an open source issue" do
    allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
    allow(client).to receive(:add_issue_comment)
    allow(client).to receive(:close_issue)

    result = described_class.call(client: client, job: job, comment: "Landed at abc123.", log: log)

    expect(result).to eq(:closed)
    expect(client).to have_received(:add_issue_comment).with(repository.slug, 42, "Landed at abc123.")
    expect(client).to have_received(:close_issue).with(repository.slug, 42)
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "does nothing when the source issue is already closed" do
    allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "closed"))
    allow(client).to receive(:add_issue_comment)
    allow(client).to receive(:close_issue)

    expect(described_class.call(client: client, job: job, comment: "Landed.", log: log)).to eq(:already_closed)
    expect(client).not_to have_received(:add_issue_comment)
    expect(client).not_to have_received(:close_issue)
    expect(job.reload.source_issue_closed_at).to be_present
  end

  it "does not read or close an issue for a non-issue Job" do
    direct = Factories.job_record(user: user, repository: repository, issue_number: nil, kind: "direct")
    allow(client).to receive(:fetch_issue)

    expect(described_class.call(client: client, job: direct, comment: "Landed.", log: log)).to eq(:ineligible)
    expect(client).not_to have_received(:fetch_issue)
  end

  it "logs GitHub errors and returns failure without raising" do
    allow(client).to receive(:fetch_issue).and_return(OpenStruct.new(state: "open"))
    allow(client).to receive(:add_issue_comment)
    allow(client).to receive(:close_issue).and_raise(Octokit::Error.new)

    expect(described_class.call(client: client, job: job, comment: "Landed.", log: log)).to eq(:failed)
    expect(log).to have_received(:call).with(a_string_including("could not close source issue #42"), kind: "system")
  end
end
