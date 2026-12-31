require "rails_helper"

RSpec.describe StackChildPullRequestRetargeter do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let_it_be(:parent) { Factories.job(user: user, repository: repository, pr_number: 10, branch_name: "syrus/parent") }
  let(:client) { GithubClient.new(user: user, access_token: "ghp_test") }

  def stub_retarget(number, status: 200)
    stub_request(:patch, "https://api.github.com/repos/acme/widgets/pulls/#{number}")
      .with(body: hash_including(base: "main"))
      .to_return(status: status, body: "{}", headers: { "Content-Type" => "application/json" })
  end

  def child(pr_number:, **attrs)
    Factories.job(user: user, repository: repository, pr_number: pr_number, branch_name: "syrus/child-#{pr_number}", **attrs)
      .tap { |job| job.update_columns(parent_job_id: parent.id) }
  end

  it "retargets open child PRs and skips excluded, closed, and PR-less children" do
    open_child = child(pr_number: 11)
    skipped = child(pr_number: 12)
    closed = child(pr_number: 13)
    closed.update_columns(state: "closed")
    child(pr_number: nil)
    update = stub_retarget(11)

    retargeted = described_class.call(client: client, parent: parent, base: "main", skip_job_ids: [ skipped.id ])

    expect(retargeted).to eq([ open_child ])
    expect(update).to have_been_requested.once
  end

  it "keeps going when GitHub refuses a retarget" do
    child(pr_number: 11)
    second = child(pr_number: 12)
    failed = stub_retarget(11, status: 422)
    succeeded = stub_retarget(12)

    expect(described_class.call(client: client, parent: parent, base: "main")).to eq([ second ])
    expect(failed).to have_been_requested
    expect(succeeded).to have_been_requested
  end
end
