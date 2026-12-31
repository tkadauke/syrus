require "rails_helper"

RSpec.describe "Chats", type: :request do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets") }

  before { sign_in_as(user) }

  describe "GET /chats/:id" do
    it "serves the React app shell" do
      chat = ChatSession.create!(user: user, repository: repo, last_message_at: Time.current)

      get chat_path(chat)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include('id="syrus-spa-root"')
    end

    it "does not serve the React app shell for another user's chat" do
      other_user = Factories.user
      other_repo = Factories.repository(user: other_user, owner: "other", name: "private")
      other_chat = ChatSession.create!(user: other_user, repository: other_repo, title: "Private chat")

      get chat_path(other_chat)

      expect(response).to redirect_to(root_path)
      expect(response.body).not_to include('id="syrus-spa-root"')
    end
  end

  it "does not route the retired legacy HTML chat endpoints" do
    expect {
      Rails.application.routes.recognize_path("/chats", method: :post)
    }.to raise_error(ActionController::RoutingError)
    expect {
      Rails.application.routes.recognize_path("/chats/1/message", method: :post)
    }.to raise_error(ActionController::RoutingError)
  end

  it "serves the SPA shell for retired legacy HTML chat GET paths instead of 404ing" do
    [ "/chats/new", "/chats/new/legacy", "/chats/1/legacy", "/chats/1/messages" ].each do |path|
      get path

      expect(response).to have_http_status(:ok), "expected #{path} to serve the SPA shell"
      expect(response.body).to include('id="syrus-spa-root"')
    end
  end
end
