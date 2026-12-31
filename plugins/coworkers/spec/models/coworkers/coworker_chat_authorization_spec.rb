require "rails_helper"

RSpec.describe Coworkers::Coworker do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    described_class.create!(
      owner_user: owner, name: "Reader", handle: "reader", workspace_repo: repository.remote_url
    )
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
