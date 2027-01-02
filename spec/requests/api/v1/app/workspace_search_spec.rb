require "rails_helper"
require_relative "../../../../support/shared_examples/navigation_provider"

RSpec.describe "Workspace search actions", type: :request do
  include_context "navigation provider requests"
  let(:user) { Factories.user(admin: false, github_token: "test-token") }
  let(:repo) { Factories.repository(user:, name: "widgets", default_branch: "main") }

  before { sign_in_as(user) }

  def read(operation, **options)
    params = { account: user.id, route: "/repositories/#{repo.id}", provider: "core.scopedSearch", selection: [], query: "" }
    post "/api/v1/app/actions/#{operation}", params: params.merge(options), as: :json
    response.parsed_body.fetch("rows")
  end

  it "resolves a current destination without recording a visit or accepting an external route" do
    repo
    scope = navigation_manifest.fetch("scope")
    expect {
      post "/api/v1/app/navigation/resolve", params: { scope:, navigation_route: "/repositories/#{repo.id}" }, as: :json
    }.not_to change(NavigationUsage, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to contain_exactly(include("url" => "/repositories/#{repo.id}"))
    post "/api/v1/app/navigation/resolve", params: { scope:, navigation_route: "//external.example" }, as: :json
    expect(response.parsed_body.fetch("targets")).to be_empty
  end

  it "offers repository code only for readable sources and limits choices to the actor" do
    other = Factories.repository(name: "private")
    expect(read(:discover).pluck("key")).to include("code", "currentCode", "docs")
    expect(read(:lookup, command: "code", query: "wid")).to include(include("id" => repo.id.to_s, "revision" => repo.slug))
    expect(read(:lookup, command: "code", query: "private")).to be_empty
    expect(read(:lookup, command: "currentCode", route: "/app-shell/repositories/#{repo.id}/documents").pluck("id")).to eq([ repo.id.to_s ])
    expect(read(:discover, route: "/repositories/#{other.id}").pluck("key")).not_to include("currentCode")
    post "/api/v1/app/workspace_search/code", params: { account: user.id, repository_id: other.id, slug: other.slug, query: "test" }, as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "searches with an active membership installation alone" do
    user.update!(github_token: nil)
    repo.repository_memberships.find_by!(user:).update!(installation: Factories.installation(user:))
    stub_repository_content(repo, files: { "widget.rb" => "class Widget" })

    expect(read(:discover).pluck("key")).to include("code", "currentCode")
    expect(read(:lookup, command: "code").pluck("id")).to include(repo.id.to_s)
    post "/api/v1/app/workspace_search/code", params: { account: user.id, repository_id: repo.id, slug: repo.slug, query: "Widget" }, as: :json
    expect(response.parsed_body.fetch("results")).to include(include("path" => "widget.rb"))
  end

  it "rejects a stale choice when a removed membership installation overrides the repository installation" do
    user.update!(github_token: nil)
    repo.update!(installation: Factories.installation(user:))
    expect(read(:lookup, command: "code").pluck("id")).to include(repo.id.to_s)
    repo.repository_memberships.find_by!(user:).update!(installation: Factories.installation(user:, removed_at: Time.current))

    expect(read(:discover).pluck("key")).not_to include("code", "currentCode")
    expect(read(:lookup, command: "code")).to be_empty
    post "/api/v1/app/workspace_search/code", params: { account: user.id, repository_id: repo.id, slug: repo.slug, query: "Widget" }, as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "withdraws repository search without a source credential and rejects malformed queries" do
    repo
    user.update!(github_token: nil)
    expect(read(:discover).pluck("key")).not_to include("code", "currentCode")
    post "/api/v1/app/workspace_search/docs", params: { account: user.id, query: 42 }, as: :json
    expect(response).to have_http_status(:bad_request)
  end

  it "searches a specific path, rejects a renamed target, and refuses stale accounts" do
    stub_repository_content(repo, files: { "lib/a.rb" => "foo\nbar", "test/b.rb" => "bar" })
    params = { account: user.id, repository_id: repo.id, slug: repo.slug, query: "bar", path: "lib" }
    post "/api/v1/app/workspace_search/code", params:, as: :json
    expect(response.parsed_body.fetch("results")).to contain_exactly(include("path" => "lib/a.rb", "line" => 2))
    repo.update!(name: "renamed")
    post "/api/v1/app/workspace_search/code", params:, as: :json
    expect(response).to have_http_status(:conflict)
    post "/api/v1/app/workspace_search/docs", params: { account: -1, query: "workflow" }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "returns documentation snippets and only the viewer's active chat targets" do
    post "/api/v1/app/workspace_search/docs", params: { account: user.id, query: "workflow" }, as: :json
    expect(response.parsed_body.fetch("results")).to include(include("snippet", "heading"))
    chat = ChatSession.create!(user:, title: "Project notes")
    expect(read(:discover).pluck("key")).not_to include("proposals")
    private_chat = ChatSession.create!(user: Factories.user, title: "Project secrets")
    private_chat.proposals.create!(slug: "private-widget", title: "Private widget", body: "Other user")
    proposal = chat.proposals.create!(slug: "add-widget", title: "Add widget", body: "A new widget")
    choices = read(:lookup, command: "proposals", query: "project")
    expect(choices.pluck("id")).to eq([ chat.id.to_s ])
    params = { q: "widget", account: user.id, chat_revision: choices.first.fetch("revision") }
    get "/api/v1/app/chats/#{chat.id}/proposals/search", params: params
    expect(response.parsed_body.fetch("proposals")).to contain_exactly(include("id" => proposal.id))
    get "/api/v1/app/chats/#{chat.id}/proposals/search", params: params.merge(chat_revision: "expired")
    expect(response).to have_http_status(:conflict)
    expect(read(:discover, route: "/chats/#{chat.id}").pluck("key")).to include("currentProposals", "chats")
  end
end
