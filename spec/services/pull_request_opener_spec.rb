require "rails_helper"

RSpec.describe PullRequestOpener do
  let(:user) { Factories.user(github_token: "ghp_test_token") }
  let(:repository) do
    Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main")
  end

  let(:endpoint) { "https://api.github.com/repos/acme/widgets/pulls" }
  let(:headers) { { "Content-Type" => "application/json" } }
  let(:lookup_headers) { headers.merge("Cache-Control" => "private, max-age=600", "Date" => Time.now.httpdate) }

  def stub_lookup(head, base: "main", url: endpoint, existing: nil)
    stub_request(:get, url).with(query: hash_including(state: "open", base: base, head: head))
      .to_return(body: (existing ? [ { number: existing } ] : []).to_json, headers: lookup_headers)
  end

  def stub_creation(number, head:, base: "main", url: endpoint)
    stub_lookup(head, base: base, url: url)
    stub_request(:post, url).with(body: hash_including(base: base, head: head, title: "T", body: "B"))
      .to_return(status: 201, body: { number: number }.to_json, headers: headers)
  end

  def stub_ambiguous_creation(head, status:, message:, number:)
    stub_lookup(head).then.to_return(body: [ { number: number } ].to_json, headers: headers)
    stub_request(:post, endpoint).to_return(status: status, body: { message: message }.to_json, headers: headers)
  end

  it "creates a pull request and returns the new PR number" do
    stub_creation(99, head: "acme:syrus/issue-1-1")

    opener = described_class.new(repository)
    expect(opener.open(branch: "syrus/issue-1-1", title: "T", body: "B")).to eq(99)
  end

  it "returns an already-open PR for the same head and base instead of creating another one" do
    stub_lookup("acme:syrus/issue-1-1", existing: 88)

    expect(described_class.new(repository).open(branch: "syrus/issue-1-1", title: "T", body: "B")).to eq(88)
    expect(a_request(:post, endpoint)).not_to have_been_made
  end

  it "recovers from any 422 when the head lookup finds the PR, whatever the message says" do
    stub_ambiguous_creation("acme:b", status: 422, message: "Validation Failed", number: 91)

    expect(described_class.new(repository).open(branch: "b", title: "T", body: "B")).to eq(91)
  end

  it "re-raises a 422 when no PR exists for the head, even if the message says one does" do
    stub_lookup("acme:b")
    stub_request(:post, endpoint).to_return(status: 422, headers: headers,
      body: { message: "Validation Failed: A pull request already exists for acme:b." }.to_json)

    expect { described_class.new(repository).open(branch: "b", title: "T", body: "B") }
      .to raise_error(Octokit::UnprocessableEntity)
  end

  it "refuses to create a PR whose head is not ahead of base when asked to require commits" do
    stub_lookup("acme:b")
    stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/main...acme:b")
      .to_return(body: { ahead_by: 0 }.to_json, headers: headers)

    expect { described_class.new(repository).open(branch: "b", title: "T", body: "B", require_commits: true) }
      .to raise_error(PullRequestOpener::NoCommitsBetween)
    expect(a_request(:post, endpoint)).not_to have_been_made
  end

  it "creates the PR when the head is ahead of base and commits are required" do
    stub_creation(5, head: "acme:b")
    stub_request(:get, "https://api.github.com/repos/acme/widgets/compare/main...acme:b")
      .to_return(body: { ahead_by: 1 }.to_json, headers: headers)

    expect(described_class.new(repository).open(branch: "b", title: "T", body: "B", require_commits: true)).to eq(5)
  end

  it "recovers from GitHub's already-exists validation by attaching the existing PR" do
    stub_ambiguous_creation("acme:syrus/issue-1-1", status: 422, number: 89,
      message: "Validation Failed: A pull request already exists for acme:syrus/issue-1-1.")

    expect(described_class.new(repository).open(branch: "syrus/issue-1-1", title: "T", body: "B")).to eq(89)
  end

  it "recovers from a transient GitHub create response when the PR was created anyway" do
    stub_const("GithubClient::ScopedCache::STORE", ActiveSupport::Cache::MemoryStore.new)
    head = "acme:syrus/issue-1-1"
    client = GithubClient.new(user)
    # An ordinary read can still see a cached empty result after GitHub
    # accepts the write. Both idempotency reads must see current state.
    stub_lookup(head).then.to_return(body: "[]", headers: lookup_headers)
      .then.to_return(body: [ { number: 90 } ].to_json, headers: headers)
    expect(client.open_pull_request_for_head(repository.slug, base: "main", head: head)).to be_nil
    failure = stub_request(:post, endpoint).to_return(status: 502, body: { message: "Server Error" }.to_json, headers: headers)

    expect(described_class.new(repository, client: client).open(branch: "syrus/issue-1-1", title: "T", body: "B")).to eq(90)
    expect(failure).to have_been_requested.once
  end

  it "uses the Job's effective base branch while keeping the PR in the configured repository" do
    parent = Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 1,
      state: "queued",
      branch_name: "syrus/issue-1",
      pr_number: 1
    )
    job = Factories.job_record(user: user, repository: repository, issue_number: 2, state: "queued")
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual", created_by_user: user)
    stub_creation(100, head: "acme:syrus/issue-2-2", base: "syrus/issue-1")

    opener = described_class.new(repository)
    pr_number = opener.open(branch: "syrus/issue-2-2", title: "T", body: "B", job: job)

    expect(pr_number).to eq(100)
  end

  it "uses the Job's target_branch override instead of the repository default or stack resolution" do
    job = Factories.job_record(user: user, repository: repository, issue_number: 5, state: "queued", target_branch: "release/4.2")
    stub_creation(103, head: "acme:syrus/issue-5-5", base: "release/4.2")

    opener = described_class.new(repository)
    pr_number = opener.open(branch: "syrus/issue-5-5", title: "T", body: "B", job: job)

    expect(pr_number).to eq(103)
  end

  it "qualifies the head branch with the configured repository owner" do
    fork = Factories.repository(user: user, owner: "octavia", name: "widgets", default_branch: "main")
    stub_creation(101, head: "octavia:syrus/issue-3-3", url: "https://api.github.com/repos/octavia/widgets/pulls")

    opener = described_class.new(fork)
    pr_number = opener.open(branch: "syrus/issue-3-3", title: "T", body: "B")

    expect(pr_number).to eq(101)
  end

  it "opens a cross-fork PR with the fork owner in head and the upstream slug as base repo" do
    upstream = Factories.repository(user: user, owner: "acme", name: "widgets", default_branch: "main")
    fork = Factories.repository(user: user, owner: "forker", name: "widgets", default_branch: "main")
    stub_creation(102, head: "forker:syrus/issue-4-4")

    opener = described_class.new(upstream, head_repository: fork)
    pr_number = opener.open(branch: "syrus/issue-4-4", title: "T", body: "B")

    expect(pr_number).to eq(102)
  end
end
