require "rails_helper"

RSpec.describe "GitHub repository actions", type: :request do
  let!(:bootstrap_admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(github_token: "ghp_user") }
  let(:repo) { Factories.repository(user:) }
  let!(:issues) do
    [ 8, 12 ].map do |number|
      GithubSource::Issue.create!(repository: repo, github_id: 500 + number, number:, state: "open", title: "Regression #{number}",
        labels: [], html_url: "https://github.com/#{repo.slug}/issues/#{number}")
    end
  end

  before { sign_in_as(user) }

  def read(command = nil, selection: [])
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", as: :json,
      params: { provider: "github_source.github", account: user.id, route: "/", selection:, command:, query: "" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "checks the whole selection again before any GitHub write" do
    targets = read("close").map { |item| item.except("label") }
    expect(read(selection: targets).pluck("key")).to include("closeSelected", "delegateSelected")
    issues.first.update!(state: "closed")
    expect(read(selection: targets).pluck("key")).not_to include("closeSelected")
    post "/api/v1/app/repositories/#{repo.id}/issues/bulk", as: :json,
      params: { account: user.id, action_targets: targets, issue_numbers: [ 12, 8 ], bulk_action: "close" }
    expect(response).to have_http_status(:conflict)
    expect(issues.last.reload.state).to eq("open")
  end

  it "hides source actions after disconnection and checks read-only issue selections" do
    reader = Factories.user
    repo.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)
    post "/api/v1/app/actions/discover", as: :json, params: {
      account: reader.id, route: "/", provider: "github_source.github", selection: [ GithubSource::Actions.identity(repo, issues.first) ]
    }
    keys = response.parsed_body.fetch("rows").pluck("key")
    expect(keys).to include("copy", "discuss", "clone")
    expect(keys & %w[delegate close poll sync]).to be_empty
    sign_in_as(user)
    repo.github_input_source.destroy!
    expect(read).to be_empty
  end

  it "keeps already delegated issues out of the current repository picker" do
    issues.each { |issue| issue.update!(labels: [ { "name" => repo.trigger_label } ]) }
    post "/api/v1/app/actions/discover", as: :json, params: {
      account: user.id, route: "/", provider: "github_source.github", selection: [],
      current: { type: "repository", id: repo.id.to_s, revision: repo.updated_at.utc.iso8601(6) }
    }
    keys = response.parsed_body.fetch("rows").pluck("key")
    expect(keys).to include("poll", "close")
    expect(keys).not_to include("delegate")
  end

  it "allows a scoped close and removes closed issues from choices" do
    target = read("close").first
    stub_request(:patch, "https://api.github.com/repos/#{repo.slug}/issues/12").to_return(status: 200, body: "{}", headers: { "Content-Type" => "application/json" })
    post "/api/v1/app/repositories/#{repo.id}/issues/close", as: :json,
      params: { account: user.id, issue_number: 12, action_targets: [ target ] }
    expect(response).to have_http_status(:ok)
    expect(issues.last.reload.state).to eq("closed")
    expect(read("close").pluck("id")).to eq([ "#{repo.id}:8" ])
  end
end
