require "rails_helper"

RSpec.describe "Chat creation provider routing", type: :request do
  let(:user) { Factories.user(claude_oauth_token: "oat-test", codex_api_key: "sk-test", chat_provider: "codex") }

  before do
    sign_in_as(user)
    allow(App::ProviderAvailability).to receive(:for_user).and_return(
      state: "available", usage: { remaining_percent: 20, observed_at: Time.current.iso8601 }
    )
  end

  def create_chat(extra = {})
    post "/api/v1/app/chats", params: { chat_message: { text: "Hello" } }.merge(extra)
    ChatSession.order(:id).last
  end

  it "keeps the configured chat provider when no rule matches" do
    expect(create_chat.chat_provider).to eq("codex")
  end

  context "with a chat-role usage rule" do
    before do
      ProviderRoutingRule.create!(
        scope_type: "user", scope_id: user.id,
        trigger: { type: "chat_role", role: "chat:planner" },
        conditions: { usage: { provider: "codex", remaining_percent_less_than: 25 } },
        action: { strategy: "fallback_order", candidates: [ { provider: "claude" }, { provider: "codex" } ] }
      )
    end

    it "routes a new chat to the rule's first candidate and keeps it pinned" do
      chat = create_chat
      expect(chat.chat_provider).to eq("claude")

      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available", usage: { remaining_percent: 90 })
      expect(chat.reload.pin_chat_provider!).to eq("claude")
    end

    it "lets an explicit chat_provider override the rule" do
      expect(create_chat(chat_provider: "codex").chat_provider).to eq("codex")
    end
  end
end
