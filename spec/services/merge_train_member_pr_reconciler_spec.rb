require "rails_helper"

RSpec.describe MergeTrainMemberPrReconciler do
  let(:user) { Factories.user(github_token: "ghp_test") }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:epic) { Factories.epic(user: user, repository: repository) }
  let(:train) { MergeTrain.create!(epic: epic, repository: repository, base_branch: "master") }
  let(:member_job) do
    Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 1,
                          pr_number: 501, branch_name: "syrus/issue-1")
  end
  let(:client) { GithubClient.for(repository: repository, user: user) }
  let(:comments) { "https://api.github.com/repos/acme/widgets/issues/501/comments" }
  let(:pull) { "https://api.github.com/repos/acme/widgets/pulls/501" }

  before do
    stub_request(:post, comments).to_return(status: 201)
    stub_request(:patch, pull).to_return(status: 200)
  end

  def call(integration_pr: nil, log: nil)
    described_class.call(client: client, repository: repository, train: train, member_job: member_job,
                          integration_pr: integration_pr, log: log)
  end

  it "comments on and closes the member's PR" do
    call

    expect(WebMock).to have_requested(:post, comments).with { |request|
      body = JSON.parse(request.body).fetch("body")
      body.include?("Landed via Epic ##{epic.number} merge-train") && body.include?(member_job.slug)
    }
    expect(WebMock).to have_requested(:patch, pull).with(body: hash_including(state: "closed"))
  end

  it "mentions the integration PR number in the comment when one is given" do
    integration_pr = OpenStruct.new(number: 999)

    call(integration_pr: integration_pr)

    expect(WebMock).to have_requested(:post, comments).with { |request|
      JSON.parse(request.body).fetch("body").include?("integration PR #999")
    }
  end

  it "does nothing when the member has no PR" do
    member_job.update!(pr_number: nil)

    call

    expect(WebMock).not_to have_requested(:post, comments)
    expect(WebMock).not_to have_requested(:patch, pull)
  end

  it "swallows an Octokit error commenting and still attempts the close" do
    stub_request(:post, comments).to_return(status: 429)
    logged = []

    expect { call(log: ->(message, kind: nil) { logged << message }) }.not_to raise_error

    expect(WebMock).to have_requested(:patch, pull).with(body: hash_including(state: "closed"))
    expect(logged.first).to include("could not comment on PR #501")
  end

  it "swallows an Octokit error closing the PR" do
    stub_request(:patch, pull).to_return(status: 403)
    logged = []

    expect { call(log: ->(message, kind: nil) { logged << message }) }.not_to raise_error

    expect(logged.first).to include("could not close PR #501")
  end
end
