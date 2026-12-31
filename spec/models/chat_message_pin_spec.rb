require "rails_helper"

RSpec.describe ChatMessagePin do
  let_it_be(:repo) { Factories.repository }
  let_it_be(:session) { ChatSession.create!(repository: repo, user: repo.user) }
  let_it_be(:message) { session.messages.create!(role: "assistant", content: { "text" => "Discuss the aqueduct." }) }

  it "creates with valid attributes" do
    pin = described_class.create!(chat_message: message)

    expect(pin).to be_persisted
    expect(pin.chat_message).to eq(message)
  end

  it "requires a chat message" do
    pin = described_class.new

    expect(pin).not_to be_valid
    expect(pin.errors[:chat_message]).to be_present
  end

  it "can be deleted" do
    pin = described_class.create!(chat_message: message)

    expect { pin.destroy }.to change(described_class, :count).by(-1)
  end

  it "is accessible from the chat message" do
    pin = message.pins.create!

    expect(message.pins).to include(pin)
  end

  it "broadcasts an upsert_pin app event to chat participants on create" do
    allow(AppEvents).to receive(:broadcast)
    message

    message.pins.create!

    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: repo.user,
      type: "updated",
      resource: "chat",
      id: session.id,
      changed: include("pins"),
      payload: hash_including(
        action: "upsert_pin",
        pin: { id: kind_of(Integer), chat_message_id: message.id }
      )
    ))
  end

  it "broadcasts a remove_pin app event to chat participants on destroy" do
    pin = message.pins.create!
    allow(AppEvents).to receive(:broadcast)

    pin.destroy

    expect(AppEvents).to have_received(:broadcast).with(hash_including(
      user: repo.user,
      type: "updated",
      resource: "chat",
      id: session.id,
      changed: include("pins"),
      payload: hash_including(
        action: "remove_pin",
        pin: { id: pin.id, chat_message_id: message.id }
      )
    ))
  end
end
