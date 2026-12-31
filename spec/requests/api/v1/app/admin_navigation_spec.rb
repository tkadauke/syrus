require "rails_helper"
require "tmpdir"
require_relative "../../../../fixtures/navigation/library"
require_relative "../../../../support/shared_examples/navigation_provider"

RSpec.describe "Admin navigation", type: :request do
  let(:user) { Factories.user(global_role: "admin") }
  let!(:person) { Factories.user(first_name: "Ada", last_name: "Lovelace", github_handle: "analytical") }
  let(:team) { Team.create!(name: "Engine builders") }
  let(:task) do
    MaintenanceTask.create!(title: "Repair widgets", task_key: "widgets-v2", definition_key: "repair_widgets",
      summary: "Private details", category: "repair", recurrence: "one_off", trigger_kind: "manual", trigger_key: "test")
  end
  let(:process) { SpawnedProcess.create!(command: "secret-command", hostname: "worker", kind: "git", started_at: Time.current) }
  let(:provider_id) { "core.admin" }
  let(:owner_id) { provider_id }
  let(:query) { "ada lovelace" }
  let(:target_id) { "entity:core.admin.user:#{person.id}" }
  let(:canonical_url) { "/admin/users/#{person.id}" }
  let(:destinations) do
    { query => canonical_url, "builders" => "/admin/teams/#{team.id}", "library" => "/admin/plugins/library",
      "repair wid" => "/admin/maintenance_tasks/#{task.id}", "process-#{process.id}" => "/admin/processes/#{process.id}" }
  end

  before do
    sign_in_as(user)
    # Keep the boot-time core registrations, with no optional discovery sources.
    Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot.with(plugins: []))
    Library.register!
  end

  def catalog = Navigation::Catalog.new(user)
  def dispatch(**params) = Navigation::Dispatch.new(catalog, params)

  def search(term, **params)
    result = dispatch(**params).search(provider_id, term)
    expect(result[:failed]).to be(false)
    result[:targets]
  end

  include_examples "a navigation provider"

  it "round trips each result through the SPA shell and restores a mixed list in saved order" do
    hits = destinations.map do |term, url|
      hit = search(term).find { |row| row[:url] == url }
      expect(hit).to include(owner: provider_id, matchKind: be_present, category: be_present, breadcrumbs: be_present)
      get hit[:url]
      expect(response).to have_http_status(:ok)
      get "/api/v1/app#{url.sub("/admin/teams/", "/teams/")}"
      expect(response).to have_http_status(:ok)
      hit
    end
    expect(dispatch.resolve(hits.pluck(:id))[:targets].pluck(:url)).to eq(destinations.values)
    [ "secret-command", "Private details", person.email_address ].each { |secret| expect(hits.to_json).not_to include(secret) }
  end

  it "matches both handles, literal text, typed identifiers and bare IDs" do
    [ "@#{person.handle}", "ANALYTICAL", "user #{person.id}", person.id.to_s ].each do |term|
      expect(search(term)).to include(include(id: target_id, matchKind: "exact"))
    end
    expect(search("Ada")).to include(include(id: target_id, matchKind: "prefix"))
    expect(search("team-#{team.id}")).to include(include(title: team.name))
    expect(search("task-#{task.id}")).to include(include(title: task.title))
    expect(search(task.id.to_s)).to include(include(title: task.title))
    expect(search("%")).to be_empty
    expect(search(query, category: "jobs")).to be_empty
    expect(search("9" * 80)).to be_empty
  end

  it "keeps exact names alongside qualified identifiers and prioritizes the ID under a tight limit" do
    [ "Team #{team.id}", "Team#{team.id}" ].each do |name|
      named = Team.create!(name:)
      expect(search(name)).to include(
        include(url: "/admin/teams/#{team.id}", matchKind: "exact"),
        include(url: "/admin/teams/#{named.id}", matchKind: "exact")
      )
      expect(search(name, limit: 1).sole[:title]).to eq(team.name)
    end
    named = Team.create!(name: "Task #{task.id}")
    expect(search(named.name).pluck(:title)).to include(named.name, task.title)
  end

  it "finds localized plugin names and refreshes saved labels in the active locale" do
    Dir.mktmpdir do |root|
      directory = Pathname(root).join("locales/de")
      directory.mkpath
      directory.join("reading.json").write({ plugin: { display_name: "Leseliste" } }.to_json)
      Syrus::PluginRegistry.register(name: "reading", version: "1.0.0", display_name: "Reading list",
        display_name_i18n_key: "reading:plugin.display_name", plugin_root: root,
        frontend: { i18n: [ "locales/*/*.json" ] }, default_enabled: true, experimental: false,
        disableable: true, requires_syrus: nil)
      id = search("Reading list").sole.fetch(:id)
      I18n.with_locale(:de) do
        expect(search("Leseliste")).to include(include(id:, title: "Leseliste", matchKind: "exact"))
        expect(search("Reading list")).to include(include(id:, title: "Leseliste"))
        expect(dispatch.resolve([ id ])[:targets].sole[:title]).to eq("Leseliste")
      end
    end
  end

  it "uses Rails translations for installed plugins without a frontend locale asset" do
    Syrus::PluginRegistry.register(name: "directory", version: "1.0.0", display_name: "Directory",
      display_name_i18n_key: "services:admin_navigation.users", default_enabled: false,
      experimental: false, disableable: true, requires_syrus: nil)
    I18n.with_locale(:de) do
      expect(search("Benutzer")).to include(include(url: "/admin/plugins/directory", title: "Benutzer"))
    end
  end

  it "only finds processes by explicit record ID and drops deleted or malformed identities" do
    hit = search("process #{process.id}").sole
    expect(search(process.id.to_s).pluck(:id)).not_to include(hit[:id])
    expect(search("secret-command")).to be_empty
    process.destroy!
    expect(dispatch.resolve([ hit[:id], "#{target_id}x", "entity:core.admin.user:0#{person.id}" ])).to eq(targets: [], failed: false)
  end

  it "localizes the current result and rejects delegated discovery and resolution" do
    user.update!(locale: "de")
    scope = catalog.as_json[:scope]
    input = { scope:, provider: provider_id, query: "process #{process.id}" }
    post "/api/v1/app/navigation/search", params: input, as: :json
    expect(response).to have_http_status(:ok)
    hit = response.parsed_body.fetch("targets").sole
    expect(hit).to include("title" => "Prozess ##{process.id}", "breadcrumbs" => [ "Administration", "Prozesse" ])

    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first)
    { search: input, resolve: { scope:, ids: [ hit.fetch("id") ] } }.each do |action, params|
      post "/api/v1/app/navigation/#{action}", params:, headers: { "Authorization" => "Bearer #{token}" }, as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "withdraws all admin metadata on demotion even for a team member" do
    ids = destinations.keys.flat_map { |term| search(term).pluck(:id) }
    team.team_memberships.create!(user:, role: "owner")
    scope = catalog.as_json[:scope]
    Factories.user(global_role: "admin")
    user.update!(global_role: "user")
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(catalog.entries.map(&:id)).not_to include(provider_id)
    (destinations.keys + [ person.id.to_s, team.id.to_s ]).each { |term| expect(search(term)).to be_empty }
    expect(dispatch.resolve(ids)[:targets]).to be_empty
  end

  it "keeps core management available with beta mode off and the plugin disabled, until removal" do
    Syrus::PluginRegistry.register(name: "test-lab", version: "1.0.0", display_name: "Trial Tools",
      default_enabled: false, experimental: true, disableable: true, requires_syrus: nil)
    AppSetting.current.update!(beta_mode_enabled: false)
    expect(search("Trial Tools")).to include(include(url: "/admin/plugins/test-lab", title: "Trial Tools"))
    expect(dispatch.resolve([ "slug:BOOK:1" ])[:targets]).to include(include(url: "/books/1"))
    PluginRecord.find_by!(name: "library").update!(enabled: false)
    hit = search("library", category: "navigation").sole
    expect(hit).to include(url: "/admin/plugins/library", category: "navigation")
    expect(dispatch.resolve([ hit[:id], "slug:BOOK:1" ])[:targets].pluck(:id)).to eq([ hit[:id] ])
    Syrus::PluginRegistry.restore(Syrus::PluginRegistry.boot_snapshot.with(plugins: []))
    expect(dispatch.resolve([ hit[:id] ])[:targets]).to be_empty
  end

  def user_queries
    queries = []
    capture = ->(*args) { queries << args.last[:sql] if args.last[:sql].match?(/SELECT .*FROM ["`](users|handles)["`]/i) }
    ActiveSupport::Notifications.subscribed(capture, "sql.active_record") { yield }
    queries
  end

  it "bounds discovery and loads saved users in a batch with fresh labels" do
    people = Array.new(6) { |i| Factories.user(name: "Navigator #{i}") }
    exact = Factories.user(name: "Navigator")
    expect(search("navigator", limit: 2).pluck(:title)).to match([ exact.name, /Navigator \d/ ])
    discovery = dispatch
    hits = nil
    # One matching query and one owner lookup, with room for a separate handle preload.
    queries = user_queries { hits = discovery.search(provider_id, "navigator").fetch(:targets) }
    expect(queries.size).to be <= 3
    ids = hits.pluck(:id)
    people.last.update!(name: "Renamed")
    service = dispatch
    result = nil
    queries = user_queries { result = service.resolve(ids) }
    expect(result[:targets].pluck(:title)).to match_array(people.map(&:name) + [ exact.name ])
    expect(queries.size).to be <= 2
  end
end
