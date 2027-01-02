require "rails_helper"

RSpec.describe "Chat preview actions", type: :request do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user, title: "Plan") }
  let(:panel) { PreviewPanel::Service.open!(chat_session: chat, title: "Draft", files: { "index.html" => "Earlier" }) }
  let(:version) { panel.current_version.id }
  let(:focus) do
    payload = Mockups::PayloadContributor.panels_json(chat, scheme: "https").first
    { type: "chat_preview", id: panel.id.to_s, revision: [ version, payload[:current_version_id], payload[:action_revision] ].join("/") }
  end
  let(:identity) { { account: user.id, version: version, revision: focus[:revision] } }
  let(:proposal) { chat.proposals.create!(title: "Build it", body: "Changes", slug: "build", kind: "job") }

  before do
    sign_in_as(user)
    version
    PreviewPanel::Service.new(panel).update!(files: { "index.html" => "Later" })
  end

  def read(command = nil)
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: {
      provider: "mockups.preview", account: user.id, route: "/chats/#{chat.id}", focus: focus, selection: [], command: command, query: ""
    }, as: :json
    response.parsed_body.fetch("rows") if response.successful?
  end

  def change(command, **values)
    patch "/api/v1/app/mockups/panels/#{panel.id}/#{command}", params: identity.merge(values), as: :json
  end

  it "discovers the open panel and offers only other versions from it" do
    expect(read.map { |row| row["key"] }).to include(*%w[export rename close copy switch attach mobile compare])
    expect(read("compare")).to contain_exactly(include("id" => panel.current_version.id.to_s))
    expect(read("switch")).to contain_exactly(include("id" => panel.current_version.id.to_s))
    expect(read.find { |row| row["key"] == "attach" }["disabled"]).to be_present
  end

  it "renames both records and rejects a close prepared before the rename" do
    mockup = Mockups::Mockup.record_publish!(panel: panel, user: user, title: panel.title, chat_session: chat)
    change("rename", title: "Revised")
    expect(response).to have_http_status(:ok)
    expect(panel.reload.title).to eq("Revised")
    expect(mockup.reload.title).to eq("Revised")
    change("close")
    expect(response).to have_http_status(:conflict)
    expect(panel.reload).to be_open
  end

  it "closes the exact open panel and retires its commands" do
    change("close")
    expect(response).to have_http_status(:ok)
    expect(panel.reload).to be_closed
    expect(read).to be_empty
  end

  it "rejects a republished preview and cross-account requests" do
    identity
    PreviewPanel::Service.new(panel).update!(files: { "index.html" => "Newest" })
    expect(read).to be_empty
    change("close")
    expect(response).to have_http_status(:conflict)
    sign_in_as(Factories.user(email_address: "second@example.org"))
    change("rename", title: "No")
    expect(response).to have_http_status(:conflict)
    expect(panel.reload.title).to eq("Draft")
  end

  it "appends the selected version and preserves existing proposal media" do
    current = "preview_panel_version:#{panel.current_version.id}"
    proposal.update!(media_ids: [ current ])
    choice = read("attach").find { |row| row["id"] == proposal.id.to_s }
    body = { attach_preview: identity.merge(panel: panel.id, proposal_revision: choice.fetch("revision")) }
    path = "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}"
    patch path, params: body, as: :json
    expect(response).to have_http_status(:ok)
    expect(proposal.reload.media_ids).to eq([ current, "preview_panel_version:#{version}" ])
    expect(read.find { |row| row["key"] == "attach" }["disabled"]).to be_present
    patch path, params: body, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "rejects proposal changes made after selection without overwriting media" do
    proposal
    choice = read("attach").first
    proposal.update!(title: "New plan")
    patch "/api/v1/app/chats/#{chat.id}/proposals/#{proposal.id}", params: {
      attach_preview: identity.merge(panel: panel.id, proposal_revision: choice.fetch("revision"))
    }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(proposal.reload.media_ids).to be_empty
  end

  it "offers only viewing commands to a share recipient" do
    viewer = Factories.user(email_address: "viewer@example.org")
    ChatShare.create!(chat_session: chat, target: viewer, shared_by_user: user)
    sign_in_as(viewer)
    post "/api/v1/app/actions/discover", params: {
      account: viewer.id, provider: "mockups.preview", route: "/chats/#{chat.id}", selection: [], focus: focus
    }, as: :json
    expect(response.parsed_body.fetch("rows").map { |row| row["key"] }).to contain_exactly(*%w[export copy switch mobile compare])
    change("close", account: viewer.id)
    expect(response).to have_http_status(:conflict)
    expect(panel.reload).to be_open
  end

  it "withdraws discovery and writes on disablement" do
    expect(read).to be_present
    PluginRecord.find_by!(name: "mockups").update!(enabled: false)
    read
    expect(response).to have_http_status(:conflict)
    change("close")
    expect(response).not_to be_successful
    expect(panel.reload).to be_open
  end
end
