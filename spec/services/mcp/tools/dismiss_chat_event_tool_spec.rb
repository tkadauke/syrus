require "rails_helper"

RSpec.describe Mcp::Tools::DismissChatEventTool do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }
  let(:event) do
    ChatScopedEvent.create!(chat_session: chat, source_kind: "job_implemented", payload: { "job_id" => 7 },
      delivery_kind: "deterministic", delivery_state: "enqueued", evaluator_state: "completed")
  end

  it "dismisses exactly the triggering event with a persisted reason" do
    allow(AppEvents).to receive(:broadcast_chat_resource)
    response = described_class.call(reason: "Already covered in the preceding operator turn.",
      server_context: { chat_session: chat, scoped_event_id: event.id })

    expect(response).not_to be_error
    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "Already covered in the preceding operator turn.")
    expect(event.dismissed_at).to be_present
    expect(chat.messages).to be_empty
    expect(AppEvents).to have_received(:broadcast_chat_resource).with(hash_including(
      chat_session_id: chat.id,
      changed: include("scoped_event_turn"),
      payload: { action: "invalidate", reason: "scoped_event_disposition_changed" }
    ))
  end

  it "is idempotent and unavailable to unrelated interactive turns" do
    context = { chat_session: chat, scoped_event_id: event.id }
    2.times { described_class.call(reason: "No update needed.", server_context: context) }
    expect(event.reload).to be_dismissed

    response = described_class.call(reason: "No update needed.", server_context: { chat_session: chat })
    expect(response).to be_error
  end
end
