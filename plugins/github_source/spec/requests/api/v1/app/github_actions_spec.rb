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

  it "filters each source's delegated issues before limiting cross-repository choices" do
    other = Factories.repository(user:)
    other.github_input_source.update!(config: { "trigger_label" => "triage" })
    issues.first.update!(labels: [ { "name" => "triage" } ])
    issues.last.update!(labels: [ { "name" => repo.trigger_label } ])
    40.times do |i|
      GithubSource::Issue.create!(repository: other, github_id: 800 + i, number: i + 1, state: "open", title: "Newer",
        labels: [ { "name" => "triage" } ], html_url: "https://github.com/#{other.slug}/issues/#{i + 1}")
    end
    expect(read("delegate").pluck("id")).to eq([ "#{repo.id}:8" ])
    issues.first.update!(labels: [ { "name" => repo.trigger_label } ])
    expect(read.pluck("key")).not_to include("delegate")
  end

  [ [ 8 ], [ 8, 12 ] ].each do |numbers|
    it "reviews and delegates #{numbers.size} issues only with the reviewed trigger label" do
      targets = issues.first(numbers.size).map { |item| GithubSource::Actions.identity(repo, item) }
      params = { account: user.id, action_targets: targets, issue_numbers: numbers, bulk_action: "delegate" }
      base = "/api/v1/app/repositories/#{repo.id}/issues"
      post "#{base}/review", as: :json, params: params
      expect(response.parsed_body).to include("slug" => repo.slug, "trigger_label" => repo.trigger_label)
      expect(response.parsed_body.fetch("issues").pluck("number")).to eq(numbers)

      endpoint = numbers.one? ? "delegate" : "bulk"
      params = { account: user.id, action_targets: targets, issue_number: numbers.first } if numbers.one?
      post "#{base}/#{endpoint}", as: :json, params: params.merge(trigger_label: "different")
      expect(response).to have_http_status(:conflict)
      numbers.each do |number|
        stub_request(:post, "https://api.github.com/repos/#{repo.slug}/issues/#{number}/labels")
          .with { |request| JSON.parse(request.body) == [ repo.trigger_label ] }
          .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      end
      post "#{base}/#{endpoint}", as: :json, params: params.merge(trigger_label: repo.trigger_label)
      expect(response).to have_http_status(:ok)
      expect(issues.select { |item| item.reload.delegated?(repo.trigger_label) }.map(&:number)).to eq(numbers)
    end
  end

  it "validates the entire Issues page including the last row before writing" do
    page = issues + 48.times.map do |i|
      GithubSource::Issue.create!(repository: repo, github_id: 800 + i, number: 100 + i, state: "open", title: "Task",
        labels: [], html_url: "https://github.com/#{repo.slug}/issues/#{100 + i}")
    end
    targets = page.map { |issue| GithubSource::Actions.identity(repo, issue) }
    params = { account: user.id, action_targets: targets, issue_numbers: page.map(&:number), bulk_action: "close" }
    post "/api/v1/app/repositories/#{repo.id}/issues/review", as: :json, params: params
    expect(response.parsed_body.fetch("issues").pluck("number")).to eq(page.map(&:number))
    page.last.update!(state: "closed")
    post "/api/v1/app/repositories/#{repo.id}/issues/bulk", as: :json, params: params
    expect(response).to have_http_status(:conflict)
    expect(page.first.reload.state).to eq("open")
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
