require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Global Search navigation", type: :request do
  include_context "navigation metadata for functional requests"

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:provider_id) { "global_search.index" }
  let(:query) { "cobalt" }
  let(:job) { Factories.job_record(user:, repository:, issue_title: "Ship", issue_body: "prepare cobalt tomorrow") }
  let(:target_id) { "slug:JOB:#{job.id}" }
  let(:owner_id) { Navigation::Catalog.new(user).owner(target_id).id }
  let(:canonical_url) { "/jobs/#{job.slug}" }

  before do
    allow(AppEvents).to receive(:broadcast)
    SyrusSearchDatabaseTasks.prepare!
    GlobalSearch::JobIndex.upsert(job)
  end

  def dispatch(**options)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), options)
  end

  def search(text = query, **options)
    response = dispatch(**options).search(provider_id, text)
    expect(response[:failed]).to be(false)
    response.fetch(:targets)
  end

  def owner(key, namespace, route, &resolve)
    provider = Class.new do
      define_singleton_method(:navigation) do
        { key:, owns: [ namespace ], routes: [ route ], categories: [ key ], anchorParam: "message_id" }
      end
      define_singleton_method(:resolve, &resolve)
    end
    Syrus::PluginRegistry.register_direct(:navigation_provider, provider)
  end

  context "with the built-in record resolver" do
    it_behaves_like "a saved navigation destination", "global_search", independent_owner: true
    include_examples "a navigation provider"

    it "shares one identity across prompt, title and slug matches and rechecks access" do
      expect(search(query, category: "jobs")).to contain_exactly(include(id: target_id, matchKind: "content",
        excerpt: "prepare cobalt tomorrow", excerptParts: include({ text: "cobalt", highlight: true })))
      expect(search("Ship", category: "jobs")).to contain_exactly(include(id: target_id, owner: owner_id))
      expect(search(job.slug, category: "jobs")).to contain_exactly(include(id: target_id, matchKind: "exact"))
      expect(search(query, category: "navigation")).to be_empty
      expect(search(query, limit: 1)).to contain_exactly(include(id: target_id))
      repository.repository_memberships.find_by!(user:).destroy!
      expect(search(query, category: "jobs")).to be_empty
      expect(dispatch.resolve([ target_id ])[:targets]).to be_empty
    end

    it "keeps the Job resolvable after disabling Search and withdraws the Search page on unload" do
      page = search.last.fetch(:id)
      PluginRecord.find_by!(name: "global_search").update!(enabled: false)
      expect(search).to be_empty
      expect(dispatch.resolve([ page, target_id ])[:targets]).to contain_exactly(include(id: target_id))
      Syrus::PluginRegistry.reset!
      expect(dispatch.resolve([ page ])[:targets]).to be_empty
      expect(search).to be_empty
    end
  end

  it "resolves repository names and saved Jobs together without the index" do
    id = "repository:#{repository.id}"
    expect(search(repository.slug)).to include(include(id:, url: "/repositories/#{repository.id}"))
    PluginRecord.find_by!(name: "global_search").update!(enabled: false)
    sign_in_as(user)
    scope = Current.set(api_user: user) { Navigation::Catalog.new(user).as_json[:scope] }
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ id, target_id ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to match([
      include("id" => id, "repository" => repository.slug),
      include("id" => target_id, "url" => canonical_url, "breadcrumbs" => include(repository.slug))
    ])
  end

  it "rejects a contributor pointing at another plugin's repository tab" do
    source = Class.new do
      def self.search_type = "foreign"
      def self.row_id_key = :foreign_id
      def self.search_rows(**) = [ { foreign_id: 7, rank: 0 } ]
    end
    path = "/repositories/#{repository.id}/plugin/tests?item_id=7"
    source.define_singleton_method(:result_json) { |**| { title: "Foreign", path: } }
    Syrus::PluginRegistry.register(name: "foreign", version: "1.0.0", default_enabled: true, disableable: true,
      experimental: false, requires_syrus: nil, provides: { "global_search:source" => source })
    expect(search("foreign")).to contain_exactly(include(viewAll: true))
    expect(dispatch.resolve([ "entity:foreign.foreign:7" ])[:targets]).to be_empty
  end

  it "adds only the original query to the localized final link" do
    # Allow cold search sources and translations to load under CI contention.
    # The blocked-index example exercises the production timeout separately.
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)

    I18n.with_locale(:de) do
      expect(search.last).to include(viewAll: true)
      hit = search("cobalt & x=1/ä?").last
      expect(hit).to include(title: "Alle Suchergebnisse anzeigen", breadcrumbs: [ "Suche" ],
        url: "/search", deepLink: "/search?query=cobalt+%26+x%3D1%2F%C3%A4%3F")
      expect(dispatch.resolve([ hit[:id], "page:global_search.results:unknown" ])[:targets])
        .to contain_exactly(include(url: "/search").and(satisfy { |target| !target.key?(:deepLink) }))
    end
    expect(search(" a ")).to be_empty
  end

  it "keeps search available when an unrelated slug declaration cannot identify its owner" do
    unrelated = Class.new do
      def self.declaration? = true
      def self.declaring_plugin = raise "offline"
    end
    Syrus::PluginRegistry.register_direct(:slug_type, unrelated)

    expect(search).to include(include(id: target_id), include(viewAll: true))
  end

  it "uses the displayed Epic number for description and slug hits in the Epics tab" do
    epic = Factories.epic(user:, repository:, number: 87123, description: "cobalt rollout")
    GlobalSearch::EpicIndex.upsert(epic)
    [ query, epic.slug ].each do |text|
      expect(search(text, category: "epics")).to contain_exactly(include(id: "slug:EPIC:#{epic.number}"))
    end
  end

  it "groups active messages by visible chat and deep-links only the best match" do
    chat = ChatSession.create!(user:, repository:, title: "Planning")
    hidden = ChatSession.create!(user:, repository:, title: "Hidden")
    hidden.chat_participants.find_by!(user:).update!(hidden_at: Time.current)
    messages = [ [ chat, "cobalt cobalt cobalt" ], [ chat, "a long cobalt message about planning" ], [ hidden, "cobalt" ] ].map do |session, text|
      ChatMessage.create!(chat_session: session, role: "user", content: { "text" => text }).tap { |m| ChatMessageSearchIndex.insert(m) }
    end
    id = "slug:CHAT:#{chat.id}"
    expect(search(query, category: "chats")).to contain_exactly(
      include(id:, deepLink: "/chats/#{chat.id}?message_id=#{messages.first.id}", excerpt: "cobalt cobalt cobalt")
    )
    expect(dispatch.resolve([ id ])[:targets].first).not_to have_key(:deepLink)
    chat.chat_participants.find_by!(user:).update!(hidden_at: Time.current)
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
  end

  context "with indexed sidebar details and no slug or navigation provider" do
    let(:allowed_paths) { %w[/notes/7 /notes/8 /notes/9 /notes/10] }
    let(:paths) { Hash.new { |_, key| "/notes/#{key}" } }
    let(:notes) { (7..10).to_h { |key| [ key, "Note #{key}" ] } }

    before do
      plugin_name = "notes"
      visible = allowed_paths
      records = notes
      destinations = paths
      source = Class.new do
        include Syrus::Host::SidebarPage
        def self.search_type = "note"
        def self.row_id_key = :note_key
        def self.search_rows(**) = (7..10).map { |key| { note_key: key, rank: key } }
      end
      source.define_singleton_method(:sidebar_pages) do
        [ { id: "#{plugin_name}.index", label: "Notes", path: "/notes", paths: [ "/notes", "/notes/:id" ],
            component: "#{plugin_name}/Notes", authorize_path: ->(path) { visible.include?(path) } } ]
      end
      source.define_singleton_method(:result_json) do |row:, user:|
        key = row.fetch(:note_key)
        # Model the single-row source contract with an observable database read.
        next unless records.key?(key) && User.uncached { User.where(id: user.id).annotate("note_visibility").exists? }

        { id: key, title: records.fetch(key), path: destinations[key], snippet: "<mark>ink</mark>" }
      end
      Syrus::PluginRegistry.register(name: plugin_name, version: "1.0.0", default_enabled: true, disableable: true,
        experimental: false, requires_syrus: nil, provides: { sidebar_page: source, "global_search:source" => source },
        routes: [ { verb: "GET", path: "/notes/:id", controller: "spa#sidebar" } ])
    end

    it "honors page authorization and reloads saved records under current access" do
      allowed_paths.delete("/notes/9")
      hits = search("ink").reject { |row| row[:viewAll] }
      expect(hits.pluck(:url)).to eq(%w[/notes/7 /notes/8 /notes/10])
      expect(hits.first).to include(id: "entity:notes.note:7", excerpt: "ink")
      notes[7] = "Renamed"
      notes.delete(8)
      allowed_paths.delete("/notes/10")
      expect(dispatch.resolve(hits.pluck(:id))[:targets]).to contain_exactly(
        include(id: hits.first[:id], owner: hits.first[:owner], title: "Renamed", url: "/notes/7")
      )
    end

    it "withdraws sidebar hits and saved destinations when their contributor is disabled" do
      ids = search("ink").reject { |row| row[:viewAll] }.pluck(:id)
      expect(ids).to include("entity:notes.note:7")
      PluginRecord.find_by!(name: "notes").update!(enabled: false)
      expect(search("ink")).to contain_exactly(include(viewAll: true))
      expect(dispatch.resolve(ids)[:targets]).to be_empty
    end

    it "rejects static actions and undeclared or foreign paths even when the source returns them" do
      paths.merge!(7 => "/notes/new", 8 => "/other/8", 9 => "//example.com/9")
      allowed_paths.concat(paths.values)
      expect(search("ink").reject { |row| row[:viewAll] }).to contain_exactly(include(url: "/notes/10"))
    end

    it "does not reuse another discovery provider's presentation for the same identity" do
      other = Class.new do
        def self.navigation = { key: "other" }
        def self.indexed_sources = []
        def self.search(_, _context)
          id = "entity:notes.note:7"
          yield source, id, { title: "Stale", path: "/notes/7" } if block_given?
          [ { id: } ]
        end
      end
      source = GlobalSearch::Query.search_source_providers.find { |provider| provider.search_type == "note" }
      other.define_singleton_method(:source) { source }
      Syrus::PluginRegistry.register_direct(:navigation_provider, other)
      expect(dispatch.search("core.other", "ink")[:targets]).to contain_exactly(include(title: "Note 7"))
      notes.delete(7)
      expect(dispatch.search("core.other", "ink")[:targets]).to be_empty
    end

    it "bounds source reads to one authorized lookup per candidate on discovery and saved resolution" do
      sign_in_as(user)
      scope = Current.set(api_user: user) { Navigation::Catalog.new(user).as_json[:scope] }
      ids = notes.keys.map { |key| "entity:notes.note:#{key}" }
      [ [ "search", { provider: provider_id, query: "ink" } ], [ "resolve", { ids: } ] ].each do |action, params|
        metrics = capture_performance_budget do
          post "/api/v1/app/navigation/#{action}", params: params.merge(scope:), as: :json
        end
        expect(response).to have_http_status(:ok)
        # Each uncached result_json needs one read. A second pass doubles that budget.
        expect(metrics[:queries].grep(/note_visibility/).size).to be <= ids.size
        expect(response.parsed_body.fetch("targets").pluck("id")).to include(*ids)
      end
    end
  end

  it "uses the authorized source row key, strips active markup and stops publishing disabled sources" do
    source = Class.new do
      def self.search_type = "note"
      def self.row_id_key = :note_key
      def self.search_rows(**) = [ { note_key: 7, rank: 0 }, { note_key: 8, rank: 1 } ]
      def self.result_json(row:, user:)
        return unless row[:note_key] == 7 && user

        { id: 99, path: "//evil", snippet: '<script>bad()</script><mark onclick="bad()">safe</mark><img src=x> text' }
      end
    end
    Syrus::PluginRegistry.register(name: "notes", version: "1.0.0", default_enabled: true, disableable: true,
      experimental: false, requires_syrus: nil, provides: { "global_search:source" => source })
    owner("notes", "entity:notes.note", "/notes/:id") do |ids, _|
      ids.map { |id| { id:, category: "all", title: "Authorized", url: "/notes/#{id.split(':').last}" } }
    end
    expect(search("safe")).to match([ include(id: "entity:notes.note:7", url: "/notes/7", excerpt: "safe text",
      excerptParts: [ { text: "safe", highlight: true }, { text: " text", highlight: false } ]), include(viewAll: true) ])
    PluginRecord.find_by!(name: "notes").update!(enabled: false)
    expect(search("safe")).to contain_exactly(include(viewAll: true))
  end

  it "reports a timed-out index without publishing partial excerpts" do
    gate = Queue.new
    stub_const("GlobalSearch::JobIndex", Class.new { define_singleton_method(:search) { |*| gate.pop } })
    expect(dispatch(category: "jobs").search(provider_id, query)).to eq(failed: true, targets: [])
  end
end
