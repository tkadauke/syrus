require "ostruct"
require "rails_helper"

RSpec.describe "API: repository GitHub issues", :ci_only, type: :request do
  include ActiveJob::TestHelper

  let(:user) { Factories.user(github_token: "ghp_user") }

  def parse_body
    JSON.parse(response.body)
  end

  def encoded_query_filter(value)
    tree = { "and" => [ { "field" => "query", "op" => "contains", "value" => value } ] }
    Base64.urlsafe_encode64(JSON.generate(tree), padding: false)
  end

  def encoded_filter(chips)
    tree = { "and" => chips }
    Base64.urlsafe_encode64(JSON.generate(tree), padding: false)
  end

  def fake_issue(repository:, number:, title: "Fix something", state: "open", labels: [], body: nil, user_login: "alice", created_at: 1.day.ago)
    issue = OpenStruct.new(
      id: number + 10_000, number: number, title: title, state: state, body: body, created_at: created_at,
      user: OpenStruct.new(login: user_login), labels: labels.map { |name| { name: name, color: "0075ca" } }
    )
    GithubSource::IssueCache.synchronize!(repository, [ issue ],
      linked_open_prs: {}, linked_lookup_numbers: {}, synced_at: Time.current, full_poll: false)
    GithubSource::Issue.find_by!(repository: repository, number: number)
  end

  def stub_close(number, status: 200)
    stub_request(:patch, "https://api.github.com/repos/acme/widgets/issues/#{number}")
      .with(body: hash_including(state: "closed"))
      .to_return(status: status, body: "{}", headers: { "Content-Type" => "application/json" })
  end

  def stub_delegate(number, status: 200)
    stub_request(:post, "https://api.github.com/repos/acme/widgets/issues/#{number}/labels")
      .with { |request| JSON.parse(request.body) == [ "syrus" ] }
      .to_return(status: status, body: "[]", headers: { "Content-Type" => "application/json" })
  end

  it "returns repository GitHub issues for the requested smart folder" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 5, title: "Open one", labels: [])
    fake_issue(repository: repository, number: 7, title: "Fix the forum", state: "closed", labels: [ "syrus", "bug" ], body: "Line one\nLine two")

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "closed" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body["folder"]).to eq("closed")
    expect(body["issue_count"]).to eq(1)
    expect(body["issues"]).to contain_exactly(include(
      "number" => 7,
      "title" => "Fix the forum",
      "body_excerpt" => "Line one Line two",
      "user_login" => "alice",
      "delegated" => true,
      "labels" => include({ "name" => "bug", "color" => "0075ca" })
    ))
    expect(body["folder_counts"]).to include({ "all" => 2, "inbox" => 1, "delegated" => 0, "open" => 1, "closed" => 1 })
    expect(body["filter"]).to eq({ "and" => [ { "field" => "preset", "op" => "is", "value" => "closed" } ] })
    expect(body.dig("paths", "app_delegate_issue_path")).to eq("/api/v1/app/repositories/#{repository.id}/issues/delegate")
    expect(body.dig("folder_paths", "open")).to eq("/repositories/#{repository.id}/plugin/issues?folder=open")
  end


  it "partitions open issues into the inbox and delegated smart folders" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 1, title: "Needs triage", labels: [])
    fake_issue(repository: repository, number: 2, title: "Already delegated", labels: [ "syrus" ])

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "inbox" }

    body = parse_body
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ 1 ])
    expect(body["folder_counts"]).to include({ "all" => 2, "inbox" => 1, "delegated" => 1, "open" => 2, "closed" => 0 })
  end


  it "filters issues by a search query within the active folder without changing other folder counts" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 1, title: "Fix the forum", labels: [])
    fake_issue(repository: repository, number: 2, title: "Unrelated", labels: [])

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "open", q: encoded_query_filter("forum") }

    body = parse_body
    expect(body["query"]).to eq("forum")
    expect(body["filter"]).to eq({ "and" => [ { "field" => "query", "op" => "contains", "value" => "forum" } ] })
    expect(body["issue_count"]).to eq(1)
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ 1 ])
    expect(body["folder_counts"]["open"]).to eq(2)
  end


  it "exposes the FilterBar schema for the issues search chip" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")

    get "/api/v1/app/repositories/#{repository.id}/issues"

    fields = parse_body["filter_schema"].index_by { |field| field["field"] }
    expect(fields.fetch("query")).to include("free_text_search" => true, "bucket" => "string")
    expect(fields.keys).to include("author", "label", "delegated", "state")
  end


  it "filters issues by author, label, delegated state, and issue state" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 1, title: "Matching", labels: [ "syrus", "bug" ], user_login: "ada")
    fake_issue(repository: repository, number: 2, title: "Wrong author", labels: [ "syrus", "bug" ], user_login: "grace")
    fake_issue(repository: repository, number: 3, title: "Wrong label", labels: [ "syrus", "feature" ], user_login: "ada")
    fake_issue(repository: repository, number: 4, title: "Not delegated", labels: [ "bug" ], user_login: "ada")
    fake_issue(repository: repository, number: 5, title: "Closed", state: "closed", labels: [ "syrus", "bug" ], user_login: "ada")

    q = encoded_filter([
      { "field" => "author", "op" => "contains", "value" => "ada" },
      { "field" => "label", "op" => "contains", "value" => "bug" },
      { "field" => "delegated", "op" => "is", "value" => "true" },
      { "field" => "state", "op" => "is", "value" => "open" }
    ])
    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "open", q: q }

    body = parse_body
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ 1 ])
    expect(body["issue_count"]).to eq(1)
    expect(body["folder_counts"]).to include({ "all" => 5, "inbox" => 1, "delegated" => 3, "open" => 4, "closed" => 1 })
  end


  it "lets an explicit filter replace the complete delegated preset" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 1, title: "Delegated", labels: [ "syrus" ])
    fake_issue(repository: repository, number: 2, title: "Available", labels: [])

    q = encoded_filter([ { "field" => "delegated", "op" => "is", "value" => "false" } ])
    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "delegated", q: q }

    body = parse_body
    expect(body["folder"]).to eq("all")
    expect(body["filter"]).to eq({ "and" => [ { "field" => "delegated", "op" => "is", "value" => "false" } ] })
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ 2 ])
    expect(body["untouched_preset"]).to be(false)
  end


  it "filters out delegated issues regardless of JSON label formatting" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    delegated = fake_issue(repository: repository, number: 1, title: "Delegated", labels: [ "syrus" ])
    available = fake_issue(repository: repository, number: 2, title: "Available", labels: [])
    formatted_labels = '[{"name": "syrus", "color": "0075ca"}]'
    GithubSource::Issue.connection.execute(
      "UPDATE github_source_issues SET labels = #{GithubSource::Issue.connection.quote(formatted_labels)} WHERE id = #{delegated.id}"
    )

    q = encoded_filter([ { "field" => "delegated", "op" => "is", "value" => "false" } ])
    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "all", q: q }

    body = parse_body
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ available.number ])
    expect(body["folder_counts"]["delegated"]).to eq(1)
  end


  it "sorts issues by requested columns before pagination" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    fake_issue(repository: repository, number: 1, title: "Zebra", created_at: 2.days.ago)
    fake_issue(repository: repository, number: 2, title: "Alpha", created_at: 1.hour.ago)

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "open", sort: "title", direction: "asc" }

    body = parse_body
    expect(body["sort"]).to eq({ "column" => "title", "direction" => "asc" })
    expect(body["issues"].map { |issue| issue["number"] }).to eq([ 2, 1 ])
  end

  it "paginates the SQL-backed issue list and exposes only the repository fields the tab consumes" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    51.times { |index| fake_issue(repository: repository, number: index + 1, title: "Issue #{index + 1}") }

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { folder: "open", page: 2, sort: "number", direction: "asc" }

    body = parse_body
    expect(body).to include("page" => 2, "per_page" => 50, "total_pages" => 2, "issue_count" => 51)
    expect(body.fetch("issues").map { |issue| issue.fetch("number") }).to eq([ 51 ])
    expect(body.fetch("repository").keys).to contain_exactly("id", "slug", "github_url", "trigger_label", "github_rate_limit")
  end


  it "falls back to the closed folder for legacy state=closed links" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")

    get "/api/v1/app/repositories/#{repository.id}/issues", params: { state: "closed" }

    expect(parse_body["folder"]).to eq("closed")
  end


  it "distinguishes an unsynchronized empty cache without consulting GitHub" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    repository.update!(last_poll_status: "ok", last_poll_started_at: 5.minutes.ago)

    get "/api/v1/app/repositories/#{repository.id}/issues"

    expect(response).to have_http_status(:ok)
    expect(parse_body["issues"]).to eq([])
    expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    expect(parse_body["freshness"]).to include("synchronized" => false, "synced_at" => nil, "stale" => false)
  end

  it "closes and delegates GitHub issues" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 12)
    fake_issue(repository: repository, number: 13)
    close = stub_close(12)
    delegate = stub_delegate(13)

    post "/api/v1/app/repositories/#{repository.id}/issues/close", params: { issue_number: 12, folder: "open" }
    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq(I18n.t("api.repositories.issue_closed", number: 12))
    expect(close).to have_been_requested
    expect(parse_body.fetch("changed_issues")).to contain_exactly(include("number" => 12, "state" => "closed"))
    expect(parse_body).not_to have_key("filter_schema")
    expect(GithubSource::Issue.where(repository: repository).find_by!(number: 12).state).to eq("closed")

    post "/api/v1/app/repositories/#{repository.id}/issues/delegate", params: { issue_number: 13, folder: "open" }
    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq(I18n.t("api.repositories.issue_delegated", number: 13))
    expect(delegate).to have_been_requested
    expect(parse_body.fetch("changed_issues")).to contain_exactly(include("number" => 13, "delegated" => true))
    expect(GithubSource::Issue.where(repository: repository).find_by!(number: 13)).to be_delegated("syrus")
  end

  it "forbids read-tier members from mutating GitHub issues" do
    owner = user
    reader = Factories.user
    repository = Factories.repository(user: owner, owner: "acme", name: "widgets", trigger_label: "syrus")
    repository.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)

    [
      [ :post, "/api/v1/app/repositories/#{repository.id}/issues/close", { issue_number: 12 } ],
      [ :post, "/api/v1/app/repositories/#{repository.id}/issues/delegate", { issue_number: 13 } ],
      [ :post, "/api/v1/app/repositories/#{repository.id}/issues/bulk", { issue_numbers: %w[4 8], bulk_action: "delegate" } ]
    ].each do |method, path, params|
      public_send(method, path, params: params)

      expect(response).to have_http_status(:forbidden)
      expect(parse_body.dig("error", "code")).to eq("forbidden")
      expect(a_request(:any, %r{https://api.github.com/})).not_to have_been_made
    end
  end


  it "bulk closes and delegates selected GitHub issues" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 4)
    fake_issue(repository: repository, number: 8)
    delegates = [ stub_delegate(4), stub_delegate(8) ]
    close = stub_close(4)

    post "/api/v1/app/repositories/#{repository.id}/issues/bulk", params: {
      issue_numbers: %w[4 8],
      bulk_action: "delegate",
      folder: "open"
    }
    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq(I18n.t("api.repositories.bulk_delegated", count: 2))
    delegates.each { |request| expect(request).to have_been_requested }
    expect(parse_body.fetch("changed_issues").map { |row| row.fetch("number") }).to contain_exactly(4, 8)

    post "/api/v1/app/repositories/#{repository.id}/issues/bulk", params: {
      issue_numbers: %w[4 4 invalid],
      bulk_action: "close",
      folder: "open"
    }
    expect(response).to have_http_status(:ok)
    expect(parse_body["message"]).to eq(I18n.t("api.repositories.bulk_closed", count: 1))
    expect(close).to have_been_requested.once
    expect(parse_body.fetch("changed_issues")).to contain_exactly(include("number" => 4, "state" => "closed"))
  end

  it "keeps successful bulk delegates cache-consistent when a later GitHub mutation fails" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets", trigger_label: "syrus")
    fake_issue(repository: repository, number: 4)
    fake_issue(repository: repository, number: 8)
    delegates = [ stub_delegate(4), stub_delegate(8, status: 502) ]

    post "/api/v1/app/repositories/#{repository.id}/issues/bulk", params: { issue_numbers: %w[4 8], bulk_action: "delegate" }

    expect(response).to have_http_status(:bad_gateway)
    delegates.each { |request| expect(request).to have_been_requested }
    expect(GithubSource::Issue.find_by!(repository: repository, number: 4)).to be_delegated("syrus")
    expect(GithubSource::Issue.find_by!(repository: repository, number: 8)).not_to be_delegated("syrus")
  end

  it "keeps successful bulk closes cache-consistent when a later GitHub mutation fails" do
    sign_in_as(user)
    repository = Factories.repository(user: user, owner: "acme", name: "widgets")
    fake_issue(repository: repository, number: 4)
    fake_issue(repository: repository, number: 8)
    closes = [ stub_close(4), stub_close(8, status: 502) ]

    post "/api/v1/app/repositories/#{repository.id}/issues/bulk", params: { issue_numbers: %w[4 8], bulk_action: "close" }

    expect(response).to have_http_status(:bad_gateway)
    closes.each { |request| expect(request).to have_been_requested }
    expect(GithubSource::Issue.find_by!(repository: repository, number: 4).state).to eq("closed")
    expect(GithubSource::Issue.find_by!(repository: repository, number: 8).state).to eq("open")
  end


  it "rejects bulk GitHub issue commands without selected issues" do
    sign_in_as(user)
    repository = Factories.repository(user: user)

    post "/api/v1/app/repositories/#{repository.id}/issues/bulk", params: { bulk_action: "delegate" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("validation_failed")
  end
end
