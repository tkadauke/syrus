require "rails_helper"
require_relative "../../../../fixtures/navigation/library"
require_relative "../../../../support/shared_examples/navigation_provider"

RSpec.describe "Navigation", type: :request do
  let_it_be(:user) { Factories.user(global_role: "admin") }
  let(:provider_id) { "library.books" }
  let(:owner_id) { provider_id }
  let(:query) { "book" }
  let(:target_id) { "slug:BOOK:1" }
  let(:canonical_url) { "/books/1" }

  before do
    sign_in_as(user)
    Syrus::PluginRegistry.reset!
    Library.register!
  end

  def manifest = Navigation::Catalog.new(user).as_json
  def request_targets(action, **params)
    post "/api/v1/app/navigation/#{action}", params: { scope: manifest[:scope] }.merge(params), as: :json
    expect(response).to have_http_status(:ok)
    response.parsed_body.fetch("targets")
  end

  include_examples "a navigation provider"

  it "publishes the page, registered slug and localized tab with only the synthetic plugin installed" do
    expect(App::SidebarPagesPayload.new.as_json[:pages]).to include(
      include(navigation: include(aliasKeys: [ "library:reading" ], children: [ include(path: "/books/shelf") ]))
    )
    expect(SlugRefs::Resolver.resolve("BOOK-1", user:).to_h[:web_path]).to eq(canonical_url)
    expect(Syrus::Host::Navigation.indexed_id(Library::Books, { book_id: 2 })).to eq("entity:library.book:2")
    expect(manifest[:tabs]).to include(include(id: provider_id, labelKey: "library:books"))
  end

  it "enforces filters and bounds and ignores supplied identities and routes" do
    expect(request_targets(:search, provider: provider_id, query:, limit: 1, owner: "wrong", url: "//bad"))
      .to contain_exactly(include("owner" => owner_id, "url" => canonical_url))
    expect(request_targets(:search, provider: provider_id, query: "b")).to be_empty
    expect(request_targets(:search, provider: provider_id, query: "123")).to be_empty
    expect(request_targets(:search, provider: provider_id, query:, category: "jobs")).to be_empty
    expect(request_targets(:resolve, ids: [ "unknown", target_id, "slug:BOOK:99", "slug:BOOK:2" ]))
      .to match([ include("id" => target_id), include("id" => "slug:BOOK:2") ])
  end

  it "rejects old access and cannot be elevated by request metadata" do
    scope = manifest[:scope]
    Factories.user(global_role: "admin")
    user.update!(global_role: "user")
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(request_targets(:resolve, ids: [ target_id ], user_id: 1, admin: true)).to be_empty
  end

  it "withdraws disabled and removed providers across repeated registrations" do
    2.times do
      expect(manifest[:providers].pluck(:id)).to eq([ provider_id ])
      plugin = PluginRecord.find_by!(name: "library")
      plugin.update!(enabled: false)
      expect(manifest[:tabs]).to be_empty
      expect(request_targets(:resolve, ids: [ target_id ])).to be_empty
      plugin.update!(enabled: true)
      Syrus::PluginRegistry.reset!
      expect(manifest[:providers]).to be_empty
      Library.register!
    end
  end

  def add_provider(key, **options, &resolve)
    provider = Class.new do
      define_singleton_method(:navigation) { { key:, owns: [ "entity:#{key}" ], routes: [ "/items/:id" ] }.merge(options) }
      define_singleton_method(:resolve, &resolve)
    end
    Syrus::PluginRegistry.register_direct(:navigation_provider, provider)
    provider
  end

  it "isolates failed sources and resolves later matches under the same live scope" do
    broken = add_provider("broken") { [] }
    broken.define_singleton_method(:search) { |*_args| raise "offline" }
    scope = manifest[:scope]
    payload = { scope:, providers: [ "core.broken", provider_id ], query:, limit: 1 }
    post "/api/v1/app/navigation/search", params: payload, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("batches")).to include(
      "core.broken" => include("failed" => true, "targets" => []),
      provider_id => include("failed" => false, "targets" => [ include("id" => target_id) ])
    )
    PluginRecord.find_by!(name: "library").update!(enabled: false)
    post "/api/v1/app/navigation/search", params: payload, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "redacts search text from both direct and wrapped request parameters" do
    post "/api/v1/app/navigation/search", params: { scope: manifest[:scope], providers: [ provider_id ], query: "private search phrase" }, as: :json
    expect(response).to have_http_status(:ok)
    expect(request.filtered_parameters.to_json).not_to include("private search phrase")
  end

  it "rejects oversized batches before dispatch" do
    post "/api/v1/app/navigation/search", params: { scope: manifest[:scope], query:, providers: Array.new(100, provider_id) }, as: :json
    expect(response).to have_http_status(:bad_request)
  end

  it "limits aggregate metadata delays across both access checks and keeps later owners" do
    gate = Queue.new
    blocked = false
    10.times do |i|
      provider = add_provider("waiting#{i}") { [] }
      provider.define_singleton_method(:available?) { |_user| blocked ? gate.pop : true }
    end
    add_provider("ready") do |ids, _context|
      [ { id: ids.first, title: "Ready", category: "all", url: "/items/1" } ]
    end
    # A timeout during setup leaves a missing access version. Recovery then
    # correctly invalidates the scope before we can measure the request.
    scope = RSpec::Mocks.with_temporary_scope do
      stub_const("Navigation::Catalog::METADATA_BUDGET", 12.0)
      stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 1.0)
      catalog = Navigation::Catalog.new(user)
      expect(catalog).not_to be_incomplete
      catalog.as_json[:scope]
    end
    blocked = true
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ "entity:ready:1" ] }, as: :json
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("failed" => true, "targets" => [ include("title" => "Ready") ])
    # The client stops waiting after 1.5 s. This leaves 1.2 s beyond the
    # combined metadata allowance for request setup, queries and scheduling.
    expect(elapsed).to be < 1.5
  end

  it "matches whole path segments and literal queries, rejecting embedded placeholders" do
    route = "/shelves/:id/books/:id?view=full"
    routes = [ route, "/items/:id:id", "/items/pre:id", "/items/:id.json", "/find?q=:id" ]
    urls = [ "/shelves/2/books/a-1?view=full", "/shelves/2/books/a-1?view=other",
      "/shelves//books/1?view=full", "/items/12", "/items/pre1", "/items/1.json", "/find?q=1" ]
    add_provider("shelves", routes:) do |ids, _context|
      ids.zip(urls).map { |id, url| { id:, title: "Book", category: "all", url: } }
    end
    ids = urls.each_index.map { |i| "entity:shelves:#{i}" }
    expect(request_targets(:resolve, ids:).pluck("url")).to eq([ urls.first ])
    expect(manifest[:providers].find { |entry| entry[:id] == "core.shelves" }[:routes]).to eq([ route ])
  end

  it "keeps healthy owners when another registration fails after bootstrap" do
    unhealthy = false
    source = add_provider("unstable") do |ids, _context|
      [ { id: ids.first, category: "all", title: "Private", url: "/items/1" } ]
    end
    source.define_singleton_method(:access_version) { |_user| unhealthy ? raise("offline") : 1 }
    scope = manifest[:scope]
    unhealthy = true
    rows = request_targets(:resolve, scope:, ids: [ "entity:unstable:1", target_id ])
    expect(rows.pluck("id")).to eq([ target_id ])
    expect(response.parsed_body).to include("scope" => scope, "failed" => true)
    expect(request_targets(:search, scope:, provider: provider_id, query:).pluck("id")).to include(target_id)
  end

  it "still rejects a revoked grant while an unrelated registration is offline" do
    available = true
    provider = add_provider("restricted") { [] }
    provider.define_singleton_method(:available?) { |_user| available }
    unstable = add_provider("unstable") { [] }
    scope = manifest[:scope]
    unstable.define_singleton_method(:navigation) { raise "offline" }
    available = false

    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target_id ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.body).to be_empty
  end

  it "withholds hits if their discovery provider fails its final access check" do
    unhealthy = false
    source = add_provider("index") { [] }
    source.define_singleton_method(:available?) { |_user| unhealthy ? raise("offline") : true }
    source.define_singleton_method(:search) do |_query, _context|
      unhealthy = true
      [ { id: "slug:BOOK:1", excerpt: "Private" } ]
    end
    expect(request_targets(:search, provider: "core.index", query:)).to be_empty
    expect(response.parsed_body["failed"]).to be(true)
  end

  it "reserves budget for healthy owners behind blocked batches" do
    gate = Queue.new
    blocked = 3.times.map do |i|
      add_provider("blocked#{i}") { |_ids, _context| gate.pop }
      "entity:blocked#{i}:1"
    end
    rows = request_targets(:resolve, ids: blocked + [ "slug:BOOK:2", target_id ])
    expect(rows.pluck("id")).to eq([ "slug:BOOK:2", target_id ])
    expect(response.parsed_body["failed"]).to be(true)
  end

  it "omits patterns with nested repetition while accepting simple numeric suffixes" do
    add_provider("unsafe", pattern: "^(a+)+$") { [] }
    add_provider("safe", pattern: "^JOB-[0-9]+$") { [] }
    ids = manifest[:providers].pluck(:id)
    expect(ids).to include("core.safe")
    expect(ids).not_to include("core.unsafe")
  end

  it "keeps authorized owners when another fails, times out or emits unsafe and out-of-scope rows" do
    Factories.user(global_role: "admin")
    user.update!(global_role: "user")
    repo = Factories.repository(user:)
    other = Factories.repository(user: Factories.user)
    add_provider("broken") { raise "unexpected" }
    add_provider("slow") { |_ids, _context| raise Timeout::Error }
    add_provider("items") do |ids, context|
      ids.map.with_index do |id, i|
        { id:, title: context.repository_id ? "Wrong repository" : "Visible", category: "all",
          repositoryId: i.zero? ? other.id : repo.id, owner: "fake", action: "delete",
          url: [ "/items/1", "//evil", "/items/../delete", "javascript:alert(1)", "/api/delete", "/items/6" ][i] }
      end
    end
    ids = [ "entity:broken:1", "entity:slow:2" ] + (1..6).map { |i| "entity:items:#{i}" }
    rows = request_targets(:resolve, ids:, repositoryId: other.id)
    expect(response.parsed_body["failed"]).to be(true)
    expect(rows).to match([ include("title" => "Visible", "owner" => "core.items", "url" => "/items/6") ])
    expect(rows.last).not_to have_key("action")
  end

  it "rehydrates indexed matches and drops stale hits after owner disablement" do
    source = add_provider("index", categories: [ provider_id ]) { [] }
    source.define_singleton_method(:search) do |_query, _context|
      [ { id: "slug:BOOK:1", owner: "fake", title: "stale", url: "//evil", anchor: "chapter-2",
          matchKind: "content", excerpt: "Page two" } ]
    end
    expect(request_targets(:search, provider: "core.index", query:, category: provider_id)).to contain_exactly(
      include("title" => "Book 1", "owner" => provider_id, "deepLink" => "/books/1#chapter-2", "excerpt" => "Page two")
    )
    PluginRecord.find_by!(name: "library").update!(enabled: false)
    expect(request_targets(:search, provider: "core.index", query:, category: provider_id)).to be_empty
  end

  it "binds batch results to current provider permissions even if they change mid-request" do
    version = 1
    source = add_provider("private") do |ids, _context|
      version += 1
      [ { id: ids.first, category: "all", title: "Private", url: "/items/1" } ]
    end
    source.define_singleton_method(:access_version) { |_user| version }
    post "/api/v1/app/navigation/resolve", params: { scope: manifest[:scope], ids: [ "entity:private:1" ] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.body).to be_empty
  end

  it "rejects delegated requests before dispatch to arbitrary providers" do
    job = Factories.job_with_run(user:, issue_number: 101, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/navigation/resolve", params: { scope: manifest[:scope], ids: [ target_id ] },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "derives query links only on declared literal routes and bounds highlight segments" do
    source = add_provider("find", queryRoute: "/find", routes: [ "/find", "/items/:id" ]) do |ids, _|
      ids.map.with_index { |id, i| { id:, title: id, category: "all", url: i.zero? ? "/find" : "/items/2" } }
    end
    source.define_singleton_method(:search) do |_, _context|
      [
        { id: "entity:find:1", viewAll: true, deepLink: "//bad", excerptParts: [ { text: "one", highlight: true, html: "bad" } ] },
        { id: "entity:find:2", viewAll: true, excerptParts: [ { text: "x" * 321, highlight: true } ] }
      ]
    end
    rows = request_targets(:search, provider: "core.find", query: "two & three=4")
    expect(rows.first).to include("deepLink" => "/find?query=two+%26+three%3D4", "excerpt" => "one",
      "excerptParts" => [ { "text" => "one", "highlight" => true } ])
    expect(rows.last.fetch("url")).to eq("/items/2")
    expect(rows.last.keys & %w[deepLink viewAll excerptParts]).to be_empty
  end

  it "caps oversized batches and uses only the owner's declared anchor parameter" do
    source = add_provider("notes", anchorParam: "message_id") do |ids, _context|
      ids.map { |id| { id:, title: id, category: "all", url: "/items/1" } }
    end
    source.define_singleton_method(:search) do |_query, _context|
      (1..80).map { |n| { id: "entity:notes:#{n}", anchor: n.to_s, url: "/wrong" } }
    end
    rows = request_targets(:search, provider: "core.notes", query:, limit: 500)
    expect(rows.map { |row| row["id"] }).to eq((1..40).map { |n| "entity:notes:#{n}" })
    expect(rows.first["deepLink"]).to eq("/items/1?message_id=1")
    saved = request_targets(:resolve, ids: rows.pluck("id"), limit: 1)
    expect(saved).to contain_exactly(include("url" => "/items/1"))
    expect(saved.first).not_to have_key("deepLink")
  end
end
