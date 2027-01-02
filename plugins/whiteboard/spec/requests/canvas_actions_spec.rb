require "rails_helper"

RSpec.describe "Whiteboard actions", type: :request do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user, title: "Sketches") }

  before { sign_in_as(user) }

  def read(id, operation = "discover")
    post "/api/v1/app/actions/#{operation}", params: {
      provider: "whiteboard.canvas", account: user.id, route: "/chats/#{id}", selection: [],
      focus: { type: "whiteboard", id: id.to_s, revision: "editor" }, command: "export", query: "png"
    }, as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  it "limits discovery and selection formats to accessible boards" do
    expect(read(chat.id).map { |row| row.fetch("key") }).to include(*%w[snapshot rename export fit zoomIn zoomOut undo redo duplicate delete clear])
    expect(read(chat.id, "lookup")).to contain_exactly(include("id" => "PNG", "revision" => "editor"))
    other = ChatSession.create!(user: Factories.user(email_address: "other@example.org"), title: "Private")
    expect(read(other.id)).to be_empty
    expect(read(other.id, "lookup")).to be_empty
  end

  it "keeps shared boards read-only" do
    owner = Factories.user(email_address: "owner@example.org")
    shared = ChatSession.create!(user: owner, title: "Shared")
    ChatShare.create!(chat_session: shared, target: user, shared_by_user: owner)
    expect(read(shared.id).map { |row| row.fetch("key") }).to contain_exactly("export", "fit", "zoomIn", "zoomOut")
  end

  it "retires an active board's choices when the plugin is disabled" do
    expect(read(chat.id)).to be_present
    PluginRecord.find_by!(name: "whiteboard").update!(enabled: false)
    read(chat.id, "lookup")
    expect(response).to have_http_status(:conflict)
  end
end
