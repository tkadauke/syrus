require "rails_helper"

RSpec.describe Coworkers::Coworker do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    described_class.create!(
      owner_user: owner, name: "Reader", handle: "reader", workspace_repo: repository.remote_url
    )
  end

  it "resolves mixed listing and transcript scopes in call order with bounded reads" do
    chat = ChatSession.create!(user: owner, title: "Reader")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    calls = [
      [ "list_chats", { scope: "Reader" } ],
      [ "read_chat_messages", { "chat_session_id" => chat.id } ],
      [ "list_chats", { scope: "missing" } ],
      [ "list_chats", { scope: "global" } ],
      [ "list_jobs", { page: 1 } ]
    ]
    expected = [ "coworker:#{coworker.id}", "coworker:#{coworker.id}", "unresolved:missing", "global", nil ]
    reads = lambda do |copies|
      queries = []
      listener = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM\s+["`]?coworkers\b/i) }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        expect(coworker.permission_arguments_for_batch(calls * copies).pluck(:chat_scope)).to eq(expected * copies)
      end
      queries.size
    end
    baseline = reads.call(1)
    expect(reads.call(8)).to be <= baseline
  end

  describe "#authorizes_own_chat_read?" do
    # Regression: the fallback for tools without an own-chat rule was a
    # zero-argument lambda called with the tool's arguments, so every other
    # coworker tool call raised ArgumentError at the authorization gate.
    it "declines tools that have no own-chat rule instead of raising" do
      expect(coworker.authorizes_own_chat_read?("list_insights", { repository_id: 1 })).to be(false)
      expect(coworker.authorizes_own_chat_read?("read_insight", {})).to be(false)
    end

    it "authorizes listing the coworker's own chats" do
      expect(coworker.authorizes_own_chat_read?("list_chats", {})).to be(true)
      expect(coworker.authorizes_own_chat_read?("list_chats", { scope: "Reader" })).to be(true)
      expect(coworker.authorizes_own_chat_read?("list_chats", { scope: "global" })).to be(false)
    end
  end
end
