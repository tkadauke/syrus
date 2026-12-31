require "rails_helper"

RSpec.describe CloseEpicTrackingIssueJob do
  let_it_be(:user) { Factories.user(github_token: "ghp_test") }
  let_it_be(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  def epic(state: "done", issue_url: "https://github.com/acme/widgets/issues/4798")
    Factories.epic(repository: repository, state: state, github_issue_url: issue_url)
  end

  let(:issue_url) { "https://api.github.com/repos/#{repository.slug}/issues/4798" }
  let(:json_headers) { { "Content-Type" => "application/json" } }

  before do
    stub_request(:patch, issue_url).to_return(body: { state: "closed" }.to_json, headers: json_headers)
  end

  def stub_issue(state)
    stub_request(:get, issue_url).to_return(body: { state: state }.to_json, headers: json_headers)
  end

  it "closes the tracking issue of a done Epic" do
    stub_issue("open")
    target = epic

    described_class.new.perform(target.id)

    expect(a_request(:patch, issue_url).with(body: hash_including("state" => "closed"))).to have_been_made
  end

  it "does nothing when the issue is already closed" do
    stub_issue("closed")

    described_class.new.perform(epic.id)

    expect(a_request(:patch, issue_url)).not_to have_been_made
  end

  it "does nothing for an Epic that is not done" do
    stub_issue("open")

    described_class.new.perform(epic(state: "in_progress").id)

    expect(a_request(:patch, issue_url)).not_to have_been_made
  end

  it "does nothing for an Epic with no tracking issue" do
    stub_issue("open")

    described_class.new.perform(epic(issue_url: nil).id)

    expect(a_request(:patch, issue_url)).not_to have_been_made
  end

  it "does nothing for a missing Epic" do
    stub_issue("open")

    expect { described_class.new.perform(-1) }.not_to raise_error
    expect(a_request(:patch, issue_url)).not_to have_been_made
  end

  # A GitHub hiccup must never be able to fail an Epic's completion.
  it "swallows GitHub errors" do
    failure = stub_request(:get, issue_url).to_return(status: 500)

    expect { described_class.new.perform(epic.id) }.not_to raise_error
    expect(failure).to have_been_requested.at_least_once
    expect(a_request(:patch, issue_url)).not_to have_been_made
  end

  describe "Epic#github_issue_number" do
    it "extracts the issue number from the tracking URL" do
      expect(epic.github_issue_number).to eq(4798)
    end

    it "is nil when the Epic has no tracking issue" do
      expect(epic(issue_url: nil).github_issue_number).to be_nil
    end
  end
end
