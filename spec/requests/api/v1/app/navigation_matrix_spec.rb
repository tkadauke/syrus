require "rails_helper"
require_relative "../../../../support/shared_examples/navigation_provider"

RSpec.describe "Go to across registered owners", type: :request do
  include_context "signed-in navigation requests"

  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }
  let(:repo) { Factories.repository(user: admin, name: "atlas") }
  let!(:grant) { RepositoryMembership.create!(user:, repository: repo, role: "read") }
  let(:job) { Factories.job_with_run(repository: repo, issue_title: "Atlas rollout") }
  let(:epic) { Factories.epic(repository: repo, title: "Atlas plan") }
  let(:chat) { ChatSession.create!(user:, repository: repo, title: "Atlas planning") }
  let(:document) do
    repo.repository_documents.create!(title: "Atlas notes", kind: "file",
      file: { io: StringIO.new("Notes"), filename: "atlas.md", content_type: "text/markdown" })
  end

  it "withdraws mixed favorites and history after losing repository and Chat access without Search" do
    PluginRecord.find_by(name: "global_search")&.update!(enabled: false)
    run = job.runs.first
    routes = {
      "core.jobs" => "/jobs/#{job.slug}", "core.epics" => "/epics/#{epic.slug}",
      "core.chats" => "/chats/#{chat.id}", "core.repositories" => "/repositories/#{repo.id}",
      "core.repository_documents" => "/repositories/#{repo.id}/documents/#{document.id}"
    }
    sign_in_as(user)
    scope = navigation_scope
    batches = navigation_request("search", scope, query: "atlas", providers: routes.keys).fetch("batches")
    hits = routes.map do |source, url|
      rows = batches.fetch(source).fetch("targets")
      expect(rows).to include(include("url" => url))
      rows.find { |row| row["url"] == url }
    end
    hits << navigation_request("search", scope, query: run.slug, provider: "core.runs").fetch("targets").sole
    expect(hits.last.fetch("url")).to eq("/jobs/#{job.id}/runs/#{run.id}")
    hits.each do |hit|
      identity = hit.slice("id", "owner")
      navigation_request("visit", scope, **identity, foreground: true, navigation_route: hit.fetch("url"))
      expect(navigation_request("favorites", scope).fetch("recents").first).to include(identity)
      navigation_request("favorites/add", scope, **identity)
    end
    saved = navigation_request("favorites", navigation_scope)
    expect(saved.fetch("targets").pluck("url")).to eq(hits.pluck("url"))
    expect(saved.fetch("recents")).to be_empty

    grant.destroy!
    chat.chat_participants.find_by!(user:).update!(hidden_at: Time.current)
    post "/api/v1/app/navigation/favorites", params: { scope: }, as: :json
    expect(response).to have_http_status(:conflict)
    fresh = navigation_scope
    expect(navigation_request("favorites", fresh)).to include("targets" => [], "recents" => [], "usage" => {})
    expect(navigation_request("resolve", fresh, ids: hits.pluck("id")).fetch("targets")).to be_empty
    denied = navigation_request("search", fresh, query: "atlas", providers: routes.keys)
    expect(denied.fetch("batches").values).to all(include("targets" => []))
  end

  it "rejects a stale admin shortcut without renumbering the next destination" do
    person = Factories.user(first_name: "Marion", last_name: "Atlas")
    Factories.user(admin: true)
    sign_in_as(admin)
    scope = navigation_scope
    urls = [ "/admin/users/#{person.id}", "/repositories" ]
    [ [ "core.admin", "Marion Atlas" ], [ "core.pages", "Repositories" ] ].each_with_index do |(provider, query), index|
      rows = navigation_request("search", scope, provider:, query:).fetch("targets")
      row = rows.find { |hit| hit["url"] == urls[index] }
      navigation_request("favorites/add", scope, **row.slice("id", "owner"))
    end
    expect(navigation_request("favorites", navigation_scope).fetch("targets").pluck("url")).to eq(urls)
    admin.update!(global_role: "user")
    post "/api/v1/app/navigation/favorites", params: { scope:, favoritesOnly: true }, as: :json
    expect(response).to have_http_status(:conflict)
    visible = navigation_request("favorites", navigation_scope, favoritesOnly: true)
    expect(visible.fetch("targets")).to contain_exactly(include("url" => "/repositories", "position" => 2))
  end

  it "batches folder reads without fetching dashboard totals as saved folders grow" do
    sign_in_as(user)
    scope = navigation_scope
    add_folder = lambda do |index|
      user.smart_folders.create!(subject_type: "job", kind: "user_defined", name: "Orchid #{index}", filter: { "and" => [] })
    end
    measure = lambda do |expected|
      reads = []
      capture = lambda do |event|
        sql = event.payload[:sql]
        reads << sql if event.payload[:name] != "SCHEMA" && sql.match?(/\bSELECT\b/i)
      end
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        rows = navigation_request("search", scope, provider: "core.folders", query: "orchid").fetch("targets")
        expect(rows.pluck("title")).to match_array(expected.map(&:name))
      end
      expect(reads.grep(/\bCOUNT\s*\(.*\bFROM\s+["`]?\b(?:jobs|epics|workflows)\b/im)).to be_empty
      reads.size
    end
    folders = [ add_folder.call(1) ]
    measure.call(folders) # Warm page and plugin metadata before comparing batches.
    baseline = measure.call(folders)
    2.upto(10) { |index| folders << add_folder.call(index) }
    # Allow one additional bulk read, never one read per extra destination.
    expect(measure.call(folders)).to be <= baseline + 1
  end

  it "keeps page-only plugins discoverable without registering records or executable commands" do
    pages = { "review_workspace" => "/review", "calendar" => "/calendar", "agent_memory" => "/memories" }
    pages.each_key { |name| PluginRecord.find_by!(name:).update!(enabled: true) }
    sign_in_as(admin)
    manifest = navigation_manifest
    providers = manifest.fetch("providers")
    catalog = providers.find { |source| source["id"] == "core.pages" }.fetch("pageIds")
    expect(catalog.keys).to include(*pages.values)
    pages.each_key do |name|
      registration = Syrus::PluginRegistry.registered_manifest(name)
      expect(Syrus::PluginRegistry.manifest_providers_for(registration, :slug_type)).to be_empty
    end
    expect(providers.select { |source| pages.key?(source["plugin"]) }.flat_map { |source| source.fetch("owns") })
      .to all(start_with("page:"))
    expect(providers.flat_map { |source| source.fetch("owns") }).to all(match(/\A(?:page|folder|entity|slug|repository)(?::|\z)/))
    expect(catalog.keys.grep(%r{/(?:new|create|delete|logout|retry|approve)(?:/|\z)})).to be_empty
  end
end
