require "rails_helper"

RSpec.describe PullRequestMerger do
  let_it_be(:user) { Factories.user(github_token: "ghp_test_token") }
  let_it_be(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main")
  end

  subject(:merger) { described_class.new(repository, client: GithubClient.new(user)) }

  let(:endpoint) { "https://api.github.com/repos/acme/widgets/pulls/7/merge" }
  let(:title) { "Merge acme/widgets#7 via Syrus" }

  def stub_merge(method)
    stub_request(:put, endpoint)
      .with(body: hash_including(commit_title: title, merge_method: method, sha: "headsha123"))
      .to_return(status: 200, body: { merged: true, sha: "abc123" }.to_json, headers: { "Content-Type" => "application/json" })
  end

  it "merges the validated head using rebase by default" do
    stub_merge("rebase")

    result = merger.merge(pr_number: 7, commit_title: title, expected_sha: "headsha123")

    expect(result).to have_attributes(merged: true, sha: "abc123")
  end

  it "allows overriding the merge method" do
    stub_merge("squash")

    result = merger.merge(pr_number: 7, commit_title: title, expected_sha: "headsha123", merge_method: "squash")

    expect(result.merged).to be(true)
  end

  it "requires the expected head SHA so callers bind the merge to what they validated" do
    expect { merger.merge(pr_number: 7, commit_title: title, expected_sha: nil) }.to raise_error(ArgumentError)
    expect(a_request(:put, endpoint)).not_to have_been_made
  end

  it "propagates GitHub errors instead of swallowing them, leaving retry/rescue policy to the caller" do
    stub_request(:put, endpoint).to_return(status: 409, body: { message: "conflict" }.to_json)

    expect { merger.merge(pr_number: 7, commit_title: title, expected_sha: "headsha123") }.to raise_error(Octokit::Conflict)
  end
end
