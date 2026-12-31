require "rails_helper"
require_relative "../../support/walkthrough_helpers"

RSpec.describe VideoWalkthroughs::SlugType do
  include WalkthroughHelpers

  let(:owner) { Factories.user }
  let(:chat) { ChatSession.create!(user: owner) }
  let(:walkthrough) { stored_walkthrough(chat_session: chat, format: "mp4", state: "analyzed", duration_seconds: 5) }

  it "resolves an accessible walkthrough to its anchored chat media entry" do
    expect(described_class.record_for(walkthrough.id, user: owner)).to eq(walkthrough)
    PluginRecord.find_or_create_by!(name: "video_walkthroughs").update!(enabled: true, disableable: true)
    declared = Syrus::PluginRegistry.providers_for(:slug_type).find { |provider| provider.prefix == "WALKTHROUGH" }
    expect(declared.client_path(walkthrough.id)).to eq("/s/WALKTHROUGH-#{walkthrough.id}")
    expect(declared.record_for(walkthrough.id, user: owner)).to eq(walkthrough)
    expect(described_class.web_path(walkthrough)).to eq("/chats/#{chat.id}#walkthrough-#{walkthrough.id}")
  end

  it "does not expose walkthroughs from inaccessible chats" do
    outsider = Factories.user(email_address: "outsider@example.com")

    expect(described_class.record_for(walkthrough.id, user: outsider)).to be_nil
  end
end
