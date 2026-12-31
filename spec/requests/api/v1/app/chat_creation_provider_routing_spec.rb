require "rails_helper"

RSpec.describe "Chat creation provider routing", type: :request do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test", codex_api_key: "sk-test", chat_provider: "codex") }

  before do
    sign_in_as(user)
    record_usage(20)
  end

  def record_usage(remaining)
    snapshot = { "remaining_percent" => remaining }
    user.update!(codex_usage_status: "ok", codex_usage_snapshot: snapshot, codex_usage_observed_at: Time.current)
    ProviderAvailabilityEvidence.record_codex_probe!(user: user, status: "ok", snapshot: snapshot, message: "Usage observed")
  end

  def create_chat(extra = {})
    post "/api/v1/app/chats", params: { chat_message: { text: "Hello" } }.merge(extra)
    expect(response).to have_http_status(:created)
    ChatSession.find(response.parsed_body.dig("chat", "id"))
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

      record_usage(90)
      expect(chat.reload.pin_chat_provider!).to eq("claude")
    end

    it "lets an explicit chat_provider override the rule" do
      expect(create_chat(chat_provider: "codex").chat_provider).to eq("codex")
    end
  end
end
