require "rails_helper"

RSpec.describe "Coworker pending edit in Actions", type: :request do
  it "edits the reviewed About field and refuses an outstanding review after disablement" do
    plugin = PluginRecord.find_by!(name: "coworkers")
    plugin.update!(enabled: true)
    user = Factories.user(admin: true)
    chat = ChatSession.create!(user:)
    pending = chat.pending_actions.create!(action: "create_coworker",
      payload: { "name" => "Maya", "handle" => "maya", "workspace_repo" => "https://github.com/acme/homes.git", "about" => "Old role" })
    sign_in_as(user)
    path = "/api/v1/app/chats/#{chat.id}"
    lookup = lambda do
      post "/api/v1/app/actions/lookup", params: { provider: "core.chat_proposals", command: "edit_pending",
        account: user.id, selection: [], route: "/chats/#{chat.id}", query: "",
        current: { type: "chat", id: chat.id.to_s, revision: chat.reload.entity_revision.to_s } }, as: :json
      response.parsed_body.fetch("rows")
    end
    review = lambda do
      post "#{path}/action_review", params: { account: user.id, target: lookup.call.sole, command: "edit_pending" }, as: :json
      response.parsed_body.fetch("review")
    end
    patch "#{path}/pending_actions/#{pending.id}", params: { action_review: review.call, about: "New role" }, as: :json
    expect(pending.reload.payload["about"]).to eq("New role")
    token = review.call
    plugin.update!(enabled: false)
    expect(lookup.call).to be_empty
    patch "#{path}/pending_actions/#{pending.id}", params: { action_review: token, about: "Wrong role" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(pending.reload.payload["about"]).to eq("New role")
  end
end
