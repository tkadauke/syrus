require "rails_helper"

RSpec.describe Whiteboard::WorkspaceTabs do
  describe ".workspace_tabs" do
    it "declares the whiteboard tab with a component key and id namespaced under whiteboard" do
      tabs = described_class.workspace_tabs

      expect(tabs.pluck(:id)).to eq(tabs.pluck(:id).uniq)
      expect(tabs).to all(include(id: a_string_starting_with("whiteboard."), component: a_string_starting_with("whiteboard/")))
      expect(tabs).to include(
        include(
          id: "whiteboard.canvas",
          component: "whiteboard/WhiteboardTab",
          label_key: "whiteboard:tab_whiteboard"
        )
      )
    end
  end

  describe ".available_for?" do
    it "is available in every chat, matching the tab's former unconditional presence in core" do
      repository = Factories.repository
      chat_session = ChatSession.create!(user: repository.user, repository:)

      expect(described_class.available_for?(chat_session)).to be(true)
    end

    it "is available even for a chat session with no repository" do
      chat_session = ChatSession.create!(user: Factories.user, repository: nil)

      expect(described_class.available_for?(chat_session)).to be(true)
    end
  end
end
