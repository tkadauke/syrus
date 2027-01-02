require "rails_helper"

RSpec.describe "Chat actions", type: :request do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user, title: "Planning") }
  let(:message) { chat.messages.create!(role: "user", content: { "text" => "First" }) }
  let(:current) { { type: "chat", id: chat.id.to_s, revision: "draft" } }
  let(:focus) { { type: "chatMessage", id: message.id.to_s, revision: "selected" } }

  before { sign_in_as(user) }

  def read(operation = "discover", **params)
    body = { provider: "core.chat", account: user.id, route: "/chats/#{chat.id}", current:, focus:, selection: [] }
    post "/api/v1/app/actions/#{operation}", params: body.merge(params), as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["failed"]).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "limits message commands to active accessible chats and rechecks pin state" do
    expect(read.pluck("key")).to include("pin", "bookmark", "branch", "queue", "schedule", "addNote")
    message.pins.create!
    keys = read.pluck("key")
    expect(keys).to include("unpin")
    expect(keys).not_to include("pin")
    other = ChatSession.create!(user: Factories.user)
    expect(read(current: current.merge(id: other.id.to_s))).to be_empty
    expect(read(focus: focus.merge(id: "-1")).pluck("key")).not_to include("bookmark", "branch", "pin", "unpin")
  end

  it "projects only the chosen chat's pending drafts and withdraws delivered items" do
    queued = chat.queued_messages.create!(content: { "text" => "Follow up" })
    note = chat.scratchpad_items.create!(content: "Review", position: 0)
    expect(read("lookup", command: "editQueued", query: "follow")).to contain_exactly(include("id" => queued.id.to_s, "type" => "queued"))
    expect(read("lookup", command: "deleteNote", query: "")).to contain_exactly(include("id" => note.id.to_s, "type" => "notes"))
    queued.update!(delivered_at: Time.current)
    expect(read("lookup", command: "removeQueued", query: "")).to be_empty
  end

  it "branches through the chosen message in transcript order, including timestamp ties" do
    chat.messages.create!(role: "assistant", content: { "text" => "Later" }, created_at: message.created_at)
    post "/api/v1/app/chats/#{chat.id}/branch", params: { through_message_id: message.id }, as: :json
    expect(response).to have_http_status(:created)
    branch = ChatSession.find(response.parsed_body.fetch("id"))
    expect(branch.messages.pluck(:content)).to eq([ message.content ])
  end

  it "rolls back the branch if the cutoff does not belong to the source" do
    foreign = ChatSession.create!(user: user).messages.create!(role: "user", content: { "text" => "Elsewhere" })
    chat
    expect {
      post "/api/v1/app/chats/#{chat.id}/branch", params: { through_message_id: foreign.id }, as: :json
    }.not_to change(ChatSession, :count)
    expect(response).to have_http_status(:not_found)
  end

  it "rejects a queued deletion after another editor changes the selected draft" do
    draft = chat.queued_messages.create!(content: { "text" => "Original" })
    target = read("lookup", command: "removeQueued", query: "").first
    path = chat.queued_messages_payload.first.fetch(:app_delete_path)
    draft.update!(content: { "text" => "Changed" }, updated_at: draft.updated_at + 1.second)
    delete path, params: { action_revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(draft.reload.text).to eq("Changed")
    delete path, params: { action_revision: chat.queued_messages_payload.first.fetch(:action_revision) }, as: :json
    expect(response).to have_http_status(:ok)
    expect(chat.queued_messages.exists?(draft.id)).to be(false)
  end

  it "edits exactly one note, rejects its stale deletion and checks the entire previous order" do
    first = chat.scratchpad_items.create!(content: "First", position: 0)
    last = chat.scratchpad_items.create!(content: "Last", position: 1)
    target = read("lookup", command: "editNote", query: "Last").first
    path = chat.scratchpad_items_payload.last.fetch(:app_update_path)
    travel 1.second do
      patch path, params: { action_revision: target.fetch("revision"), scratchpad_item: { content: "Edited" } }, as: :json
      expect(response).to have_http_status(:ok)
      expect(last.reload.text).to eq("Edited")
    end
    delete path, params: { action_revision: target.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    order = [ first.id, last.id ]
    payload = { previous_order: order, ids: order.reverse }
    reorder = "/api/v1/app/chats/#{chat.id}/scratchpad_items/reorder"
    patch reorder, params: payload, as: :json
    expect(response).to have_http_status(:ok)
    expect(chat.scratchpad_items.reload.pluck(:id)).to eq(order.reverse)
    patch reorder, params: payload, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "requires a writable repository for job drafts" do
    selected = [ { type: "selectedText", id: "opaque", revision: "selected" } ]
    expect(read(selection: selected).pluck("key")).not_to include("messageJob", "selectionJob")
    Factories.repository(user: user)
    expect(read(selection: selected).pluck("key")).to include("messageJob", "selectionJob")
  end
end
