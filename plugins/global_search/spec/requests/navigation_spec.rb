require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Global Search navigation", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:provider_id) { "global_search.index" }
  let(:query) { "cobalt" }
  let(:job) { Factories.job_record(user:, repository:, issue_title: "Ship", issue_body: "prepare cobalt tomorrow") }
  let(:target_id) { "slug:JOB:#{job.id}" }
  let(:owner_id) { "core.records" }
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
    scope = Navigation::Catalog.new(user).as_json[:scope]
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ id, target_id ] }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("targets")).to match([
      include("id" => id, "title" => repository.slug),
      include("id" => target_id, "owner" => owner_id, "breadcrumbs" => include(repository.slug))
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
