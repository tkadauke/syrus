require "rails_helper"
require_relative "../../../../fixtures/navigation/library"

RSpec.describe "Navigation favorites", type: :request do
  let(:user) { Factories.user(global_role: "admin") }
  let(:book) { "slug:BOOK:1" }
  let(:other) { "slug:BOOK:2" }
  let(:page) { Navigation::CorePages.by_key.fetch("dashboard").id }

  before do
    sign_in_as(user)
    Syrus::PluginRegistry.reset!
    Library.register!
    Syrus::PluginRegistry.register_direct(:navigation_provider, Navigation::Pages)
    stub_const("Navigation::Catalog::METADATA_BUDGET", 5.0)
    stub_const("Navigation::Catalog::PROVIDER_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Catalog::CORE_METADATA_LIMIT", 5.0)
    stub_const("Navigation::Dispatch::PROVIDER_BUDGET", 5.0)
    stub_const("Navigation::Dispatch::BUDGET", 10.0)
  end

  def request_list(path = "", status: :ok, **params)
    scope = Navigation::Catalog.new(user.reload).as_json[:scope]
    post "/api/v1/app/navigation/favorites#{path}", params: { scope:, **params }, as: :json
    expect(response).to have_http_status(status)
    response.parsed_body if status == :ok
  end

  def visit(route, **options)
    post "/api/v1/app/navigation/visit", params: {
      scope: Navigation::Catalog.new(user.reload).as_json[:scope], navigation_route: route, foreground: true, **options
    }, as: :json
    expect(response).to have_http_status(:ok)
  end

  it "reopens with saved favorites in order and a fresh popup pick in Recent" do
    add(page, owner: "core.pages")
    add(book)
    visit("/books/1")
    visit("/books/2", id: other, owner: "library.books")

    snapshot = request_list
    expect(snapshot.fetch("targets").pluck("id")).to eq([ page, book ])
    expect(snapshot.fetch("recents").pluck("id")).to eq([ other ])
    expect(snapshot.dig("usage", book, "frequency")).to be_positive
    expect(snapshot.dig("usage", other, "picks")).to be_positive
  end

  it "learns ordinary and explicit transitions across devices and rechecks availability" do
    expect(request_list.fetch("recents")).to be_empty
    visit("/books/1", query: "private text", parentId: "untrusted", user_id: Factories.user.id)
    visit("/books/2", id: other, owner: "library.books")
    visit("/books/99")
    visit("/books/1", id: other, owner: "library.books")
    visit("/books/1", foreground: false)
    expect(user.navigation_usages.order(:target_id).pluck(:target_id, :parent_id, :selections)).to eq(
      [ [ book, nil, 0 ], [ other, nil, 1 ] ]
    )
    expect(user.navigation_usages.to_json).not_to include("private text", "/books/", "Book 1")
    device = ActionDispatch::Integration::Session.new(Rails.application)
    device.post session_path, params: { email_address: user.email_address, password: "supersecret" }
    device.post "/api/v1/app/navigation/favorites", params: { scope: Navigation::Catalog.new(user).as_json[:scope] }, as: :json
    expect(device.response.parsed_body.fetch("recents").pluck("id")).to eq([ other, book ])
    expect(add(book).fetch("recents").pluck("id")).to eq([ other ])
    PluginRecord.find_by!(name: "library").update!(enabled: false)
    expect(request_list.to_json).not_to include(book, other, "Book 2")
  end

  it "decays and caps aggregates independently of favorite positions" do
    freeze_time do
      add(other)
      add(book)
      visit("/books/1", id: book, owner: "library.books")
      row = user.navigation_usages.sole
      expect(row.last_selected_at).to eq(Time.current)
      travel 14.days
      expect(request_list.dig("usage", book, "frequency")).to be_within(0.001).of(0.2)
      visit("/books/1")
      expect(row.reload.visits).to eq(1.5)
      expect(row.selections).to eq(0.5)
      expect(row.last_selected_at).to eq(14.days.ago)
      stub_const("NavigationUsage::LIMIT", 1)
      travel 1.day
      visit("/books/2")
      expect(user.navigation_usages.pluck(:target_id)).to eq([ other ])
      travel 91.days
      expect(request_list.fetch("usage")).to be_empty
      visit("/books/1")
      expect(user.navigation_usages.pluck(:target_id)).to eq([ book ])
      expect(request_list.fetch("targets").pluck("id", "position")).to eq([ [ other, 1 ], [ book, 2 ] ])
    end
  end

  it "persists shortcut changes for only the signed-in user and reports them on verification and reload" do
    stranger = Factories.user
    user.update_sidebar_nav_hidden!([ "repositories" ])
    path = "/api/v1/app/navigation/shortcuts"
    expect(request_list["shortcutsEnabled"]).to be(true)
    patch path, params: { enabled: false, user_id: stranger.id }, as: :json
    expect(response).to have_http_status(:ok)
    expect(request_list["shortcutsEnabled"]).to be(false)
    get api_v1_app_bootstrap_path
    expect(response.parsed_body.dig("current_user", "go_to_shortcuts_enabled")).to be(false)
    expect(user.reload.sidebar_nav_hidden).to eq([ "repositories" ])
    expect(stranger.reload.go_to_shortcuts_enabled?).to be(true)
    patch path, params: { enabled: "yes" }, as: :json
    expect(response).to have_http_status(:bad_request)
    expect(user.reload.go_to_shortcuts_enabled?).to be(false)
    patch path, params: { enabled: true }, as: :json
    expect(request_list["shortcutsEnabled"]).to be(true)
  end

  def add(id, **options)
    request_list("/add", id:, owner: "library.books", **options)
  end

  it "resolves canonical identities afresh without saving search metadata or accepting a foreign user" do
    stranger = Factories.user
    add(book, user_id: stranger.id, url: "/wrong", deepLink: "/books/1#match", excerpt: "private")
    expect(add(book).fetch("targets").pluck("id", "position")).to eq([ [ book, 1 ] ])
    expect(stranger.navigation_favorites).to be_empty
    allow(Library::Books).to receive(:web_path).and_return("/books/revised")
    allow(Library::Books).to receive(:resolve).and_wrap_original do |method, *args|
      method.call(*args).map { |row| row.merge(title: "Revised") }
    end
    target = request_list.fetch("targets").sole
    expect(target).to include("title" => "Revised", "url" => "/books/revised", "owner" => "library.books")
    expect(target.keys).not_to include("deepLink", "excerpt")
    add(other, owner: "index.search", status: :not_found)
    add("slug:BOOK:99", status: :not_found)
  end

  it "shows a second device the committed order and rejects a stale or incomplete replacement" do
    add(book)
    revision = add(other).fetch("revision")
    request_list("/order", ids: [ other, book ], revision:)
    request_list("/order", ids: [ book, other ], revision:, status: :precondition_failed)
    device = ActionDispatch::Integration::Session.new(Rails.application)
    device.post session_path, params: { email_address: user.email_address, password: "supersecret" }
    device.post "/api/v1/app/navigation/favorites", params: { scope: Navigation::Catalog.new(user).as_json[:scope] }, as: :json
    current = device.response.parsed_body
    expect(current["targets"].pluck("id")).to eq([ other, book ])
    request_list("/order", ids: [ other, other ], revision: current["revision"], status: :precondition_failed)
    request_list("/remove", id: other, revision: current["revision"])
    expect(request_list["targets"].pluck("id", "position")).to eq([ [ book, 1 ] ])
  end

  it "preserves inactive positions until deliberate reordering and restores surviving records" do
    add(book)
    add(page, owner: "core.pages")
    plugin = PluginRecord.find_by!(name: "library")
    plugin.update!(enabled: false)
    hidden = request_list
    expect(hidden["targets"].pluck("id", "position")).to eq([ [ page, 2 ] ])
    expect(hidden.to_json).not_to include(book, "Book 1", "/books/1")
    plugin.update!(enabled: true)
    expect(request_list["targets"].pluck("id")).to eq([ book, page ])
    plugin.update!(enabled: false)
    request_list("/order", ids: [ page ], revision: hidden["revision"])
    plugin.update!(enabled: true)
    expect(request_list["targets"].pluck("id", "position")).to eq([ [ page, 1 ], [ book, 2 ] ])
  end

  it "withdraws missing records and loses access immediately after a role change" do
    add(book)
    allow(Library::Books).to receive(:record_for).and_return(nil)
    expect(request_list["targets"]).to be_empty
    allow(Library::Books).to receive(:record_for).and_call_original
    Factories.user(global_role: "admin")
    user.update!(global_role: "user")
    expect(request_list["targets"]).to be_empty
    add(book, status: :not_found)
  end

  it "resolves every saved identity beyond the single dispatch limit" do
    provider = Class.new do
      def self.navigation
        { key: "shelves", owns: [ "entity:shelf" ], routes: [ "/shelves/:id" ], categories: [ "navigation" ] }
      end

      def self.resolve(ids, _context)
        ids.map { |id| { id:, title: id, category: "navigation", url: "/shelves/#{id.split(':').last}" } }
      end
    end
    Syrus::PluginRegistry.register_direct(:navigation_provider, provider)
    ids = (1..Navigation::Dispatch::MAX + 1).map { |i| "entity:shelf:#{i}" }
    ids.each_with_index { |id, i| user.navigation_favorites.create!(target_id: id, owner: "core.shelves", position: i + 1) }
    expect(request_list["targets"].pluck("id")).to eq(ids)
  end

  it "rejects an edit when another device changes the order during resolution" do
    add(book)
    revision = add(other).fetch("revision")
    stale = Navigation::Favorites.new(Navigation::Catalog.new(user))
    request_list("/order", ids: [ other, book ], revision:)
    expect { stale.remove(book, revision) }.to raise_error(Navigation::Favorites::Conflict)
    expect(request_list["targets"].pluck("id")).to eq([ other, book ])
  end

  it "rolls back the complete order when the database rejects a position" do
    add(book)
    revision = add(other).fetch("revision")
    # Simulate a database failure midway through reassignment in the SQLite test database.
    connection = NavigationFavorite.connection
    connection.execute(<<~SQL)
      CREATE TEMP TRIGGER reject_position BEFORE UPDATE ON navigation_favorites
      WHEN NEW.position = 2 BEGIN SELECT RAISE(ABORT, 'position unavailable'); END
    SQL
    list = Navigation::Favorites.new(Navigation::Catalog.new(user))
    expect { list.order([ other, book ], revision) }.to raise_error(ActiveRecord::StatementInvalid)
    expect(request_list["targets"].pluck("id", "position")).to eq([ [ book, 1 ], [ other, 2 ] ])
  ensure
    connection&.execute("DROP TRIGGER IF EXISTS reject_position")
  end
end
