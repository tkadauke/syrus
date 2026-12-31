require "rails_helper"

RSpec.describe Mcp::Tools::DismissChatEventTool do
  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }
  let_it_be(:event) do
    ChatScopedEvent.create!(chat_session: chat, source_kind: "job_implemented", payload: { "job_id" => 7 },
      delivery_kind: "deterministic", delivery_state: "enqueued", evaluator_state: "completed")
  end

  it "dismisses exactly the triggering event with a persisted reason" do
    allow(ActionCable.server).to receive(:broadcast).and_call_original
    response = described_class.call(reason: "Already covered in the preceding operator turn.",
      server_context: { chat_session: chat, scoped_event_id: event.id })

    expect(response).not_to be_error
    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "Already covered in the preceding operator turn.")
    expect(event.dismissed_at).to be_present
    expect(chat.messages).to be_empty
    expect(ActionCable.server).to have_received(:broadcast).with(
      ChatChannel.stream_name(chat.id, user.id),
      hash_including("changed" => include("scoped_event_turn"),
        "payload" => hash_including("action" => "invalidate", "reason" => "scoped_event_disposition_changed"))
    )
  end

  it "is idempotent and unavailable to unrelated interactive turns" do
    context = { chat_session: chat, scoped_event_id: event.id }
    2.times { described_class.call(reason: "No update needed.", server_context: context) }
    expect(event.reload).to be_dismissed

    response = described_class.call(reason: "No update needed.", server_context: { chat_session: chat })
    expect(response).to be_error
  end
end
