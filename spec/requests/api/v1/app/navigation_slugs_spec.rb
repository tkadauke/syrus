require "rails_helper"
require_relative "../../../../support/shared_examples/navigation_provider"
require_relative "../../../../fixtures/navigation/library"

RSpec.describe "Go to slug lookup", type: :request do
  let!(:admin) { Factories.user(global_role: "admin") }
  let(:user) { Factories.user(global_role: "user") }
  # The catalog snapshots repository access before discovery or resolution.
  let!(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, issue_title: "Fix arches") }
  let(:provider_id) { "core.slugs" }
  let(:owner_id) { Navigation::Catalog.new(user).owner(target_id).id }
  let(:query) { "job #{job.id}" }
  let(:target_id) { "slug:JOB:#{job.id}" }
  let(:canonical_url) { "/jobs/JOB-#{job.id}" }

  def dispatch(**options)
    Navigation::Dispatch.new(Navigation::Catalog.new(user), options)
  end

  def search(text, **options)
    dispatch(**options).search(provider_id, text).fetch(:targets)
  end

  include_context "navigation metadata for functional requests"
  include_examples "a navigation provider"

  it "learns registered slug-only routes and concrete Job tabs without storing their paths" do
    notes = Class.new do
      include Syrus::Plugin::SlugType
      def self.prefix = "NOTE"
      def self.display_label = "Note"
      def self.client_path(id) = "/notes/#{id}"
      def self.record_for(id, user:) = user && id
      def self.web_path(id) = client_path(id)
    end
    Syrus::PluginRegistry.register_direct(:slug_type, notes)
    sign_in_as(user)
    scope = Current.set(api_user: user) { Navigation::Catalog.new(user).as_json[:scope] }
    [ "/notes/12", canonical_url, "/jobs/#{job.slug}?tab=workflows" ].each do |route|
      post "/api/v1/app/navigation/visit", params: { scope:, foreground: true, navigation_route: route }, as: :json
      expect(response).to have_http_status(:ok)
    end
    expect(user.navigation_usages.pluck(:target_id)).to contain_exactly(
      "slug:NOTE:12", target_id, "page:core.job.workflows:job.#{job.id}"
    )
  end

  it "uses the displayed Epic number and disambiguates bare digits before applying the limit" do
    epic = Factories.epic(user:, repository:, title: "Arches", number: job.id)
    [ "JOB-#{job.id}", " job#{job.id} ", " JoB  #{job.id} ", query ].each do |text|
      expect(search(text)).to contain_exactly(include(id: target_id, title: job.title, category: "jobs", matchKind: "exact"))
    end
    [ job.id.to_s, " #{job.id} " ].each do |digits|
      expect(search(digits)).to include(include(id: target_id), include(id: "slug:EPIC:#{epic.number}", url: "/epics/EPIC-#{epic.number}"))
    end
    expect(search(job.id.to_s, limit: 1, category: "epics")).to contain_exactly(include(title: epic.title))
    expect(search("job--#{job.id}")).to be_empty
    expect(search("9" * 80)).to be_empty
  end

  it "preserves Workflow anchors on saved destinations and checks access again" do
    workflow = Workflow.create!(job:, trigger_kind: "initial")
    hit = search("wf#{workflow.id}").sole
    expect(hit).to include(url: "/jobs/#{job.id}?tab=workflows#workflow-#{workflow.id}")
    expect(dispatch.resolve([ hit[:id] ])[:targets]).to contain_exactly(include(url: hit[:url]))
    stranger = Factories.user(global_role: "user")
    grant = RepositoryMembership.create!(repository:, user: stranger, role: "read")
    ids = [ hit[:id], target_id ]
    expect(Navigation::Dispatch.new(Navigation::Catalog.new(stranger), {}).resolve(ids)[:targets].pluck(:id)).to eq(ids)
    grant.destroy!
    expect(Navigation::Dispatch.new(Navigation::Catalog.new(stranger), {}).resolve(ids)[:targets]).to be_empty
  end

  it "withdraws hidden and private Chats even for saved IDs" do
    chat = ChatSession.create!(user:, title: "Private")
    id = search("CHAT-#{chat.id}").sole.fetch(:id)
    expect(search(chat.id.to_s, category: "chats")).to contain_exactly(include(id:, url: "/chats/#{chat.id}"))
    expect(Navigation::Dispatch.new(Navigation::Catalog.new(admin), {}).resolve([ id ])[:targets]).to be_empty
    ChatParticipant.find_by!(chat_session: chat, user:).update!(hidden_at: Time.current)
    expect(dispatch.resolve([ id, "slug:CHAT:999999999" ])[:targets]).to be_empty
  end

  it "batches authorized Jobs without a query per saved ID" do
    ids = 8.times.map { |n| "slug:JOB:#{Factories.job_record(user:, repository:, issue_number: n + 100).id}" }
    service = dispatch
    count = lambda do |batch|
      queries = []
      ActiveSupport::Notifications.subscribed(->(*args) { queries << args.last[:sql] }, "sql.active_record") do
        expect(service.resolve(batch)[:targets].pluck(:id)).to eq(batch)
      end
      queries.size
    end
    single = count.call(ids.take(1))
    expect(count.call(ids)).to be <= single + 1
  end

  it "discovers enabled plugin grammar without an index and drops stale or unsafe destinations" do
    Syrus::PluginRegistry.reset!
    Syrus::PluginRegistry.register_direct(:navigation_provider, Navigation::Slugs)
    Syrus::PluginRegistry.register_direct(:slug_type, SlugRefs::Types::Job)
    expect(search(query)).to contain_exactly(include(id: target_id))
    notes = Class.new do
      include Syrus::Plugin::SlugType

      def self.prefix = "NOTE"
      def self.display_label = "Note"
      def self.id_pattern = /[1-9]\d/
      def self.claims?(text) = super || text.start_with?("n:")
      def self.parse_id(text) = super(text.sub(/\An:/, "NOTE-"))
      def self.record_for(id, user:) = user && id
      def self.web_path(id)
        { 12 => "/jobs/4?tab=notes&page=#{id / 4}#note-#{id}", 13 => "//outside", 14 => "/s/NOTE-14",
          16 => "/achievements", 17 => "/service-worker.js", 18 => "/metrics", 19 => "/workflows",
          20 => "/setup", 21 => "/repositories/4/memberships",
          22 => "/app-shell/Setup/?step=2", 23 => "/Repositories/4/Memberships/#members",
          24 => "/repositories/4/plugin/notes?page=2#note-24", 25 => "/setup//" }[id]
      end
    end
    Syrus::PluginRegistry.register(name: "notes_slug_fixture", version: "1.0.0",
      default_enabled: true, disableable: true, experimental: false, requires_syrus: nil, provides: { slug_type: notes })
    id = "slug:NOTE:12"
    %w[n:12 Note12 NOTE-12 12].each do |text|
      expect(search(text)).to contain_exactly(include(id:, owner: provider_id, url: "/jobs/4?tab=notes&page=3#note-12"))
    end
    expect(search("note1")).to be_empty
    unsafe = %w[slug:NOTE:13 slug:NOTE:14 slug:NOTE:15 slug:NOTE:1 slug:NOTE:16 slug:NOTE:17 slug:NOTE:18 slug:NOTE:19]
    expect(dispatch.resolve(unsafe + [ id ])).to include(failed: false, targets: [ include(id:) ])
    expect(search("NOTE-20")).to be_empty
    expect(search("NOTE-21")).to be_empty
    saved = (20..25).map { |number| "slug:NOTE:#{number}" }
    expect(dispatch.resolve(saved)).to include(failed: false, targets: [
      include(id: "slug:NOTE:24", url: "/repositories/4/plugin/notes?page=2#note-24")
    ])
    PluginRecord.find_by!(name: "notes_slug_fixture").update!(enabled: false)
    expect(search("NOTE-12")).to be_empty
    expect(dispatch.resolve([ id ])[:targets]).to be_empty
  end

  it "reports a partial batch when a slug resolver fails and retains healthy prefixes" do
    broken = Class.new do
      include Syrus::Plugin::SlugType
      def self.prefix = "BROKEN"
      def self.record_for(id, user:) = raise("unavailable")
    end
    Syrus::PluginRegistry.register_direct(:slug_type, broken)
    result = dispatch.resolve([ "slug:BROKEN:1", target_id ])
    expect(result).to include(failed: true, targets: [ include(id: target_id) ])
    expect(dispatch.resolve([ "slug:JOB:999999999" ])).to eq(failed: false, targets: [])
  end

  it "lets an enabled explicit owner resolve direct and indexed hits to the same identity" do
    Library.register!
    service = Navigation::Dispatch.new(Navigation::Catalog.new(admin), {})
    direct = service.search(provider_id, "book1")[:targets].sole
    expect(direct).to include(id: "slug:BOOK:1", owner: "library.books", url: "/books/1")
    expect(service.search("library.books", "book")[:targets]).to include(include(direct.except(:matchKind)))
  end

  it "round trips the authorized URL through the app API and Rails router" do
    sign_in_as(user)
    text = query
    scope = Current.set(api_user: user) { Navigation::Catalog.new(user).as_json[:scope] }
    post "/api/v1/app/navigation/search", params: { scope:, provider: provider_id, query: text }, as: :json
    expect(response).to have_http_status(:ok)
    target = response.parsed_body.fetch("targets").sole
    expect(Rails.application.routes.recognize_path(target.fetch("url"))).to include(controller: "spa", id: job.slug)
    post "/api/v1/app/navigation/resolve", params: { scope:, ids: [ target.fetch("id") ] }, as: :json
    expect(response.parsed_body.fetch("targets")).to contain_exactly(include("url" => canonical_url))
  end
end
