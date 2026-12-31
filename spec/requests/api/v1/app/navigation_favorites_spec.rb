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
    sign_in_as(user.reload)
    current = request_list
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
    ids = Navigation::CorePages.visible_to(user).map(&:id)
    expect(ids.size).to be > Navigation::Dispatch::MAX
    ids.each_with_index { |id, i| user.navigation_favorites.create!(target_id: id, owner: "core.pages", position: i + 1) }
    expect(request_list["targets"].pluck("id")).to eq(ids)
  end
end
