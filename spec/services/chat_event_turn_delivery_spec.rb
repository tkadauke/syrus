require "rails_helper"

RSpec.describe "live chat event turn disposition" do
  let_it_be(:user) { Factories.user(claude_oauth_token: "oat-test") }
  let_it_be(:chat) { ChatSession.create!(user: user, chat_provider: "claude") }
  let(:event) do
    ChatScopedEvent.create!(chat_session: chat, source_kind: "job_implemented", payload: { "job_id" => 12 },
      delivery_kind: "deterministic", delivery_state: "enqueued", evaluator_state: "completed")
  end
  let(:trigger) { chat.messages.create!(role: "system", content: { "text" => "Outcome", "scoped_event_id" => event.id }) }

  after { ChatMcpStdioFallback.reset_for_test! }

  def perform_turn
    ChatTurnJob.agent_runner = lambda do |**|
      yield if block_given?
      AgentInvocation::Result.new(turns: 1, exit_status: 0, timed_out: false, is_error: false,
        outcome: "success", final_text: nil, session_id: "delivery")
    end
    ChatTurnJob.perform_now(chat.id, trigger.id)
  end

  it "records visible delivery against the assistant message" do
    trigger
    message = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "The Job is ready." } ], chat_scoped_event: event, chat_turn_message: trigger)

    perform_turn

    expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: message.id)
  end

  it "removes assistant output after explicit dismissal and releases the turn slot normally" do
    trigger
    message = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "draft" } ], chat_scoped_event: event, chat_turn_message: trigger)
    checkpoint = chat.context_checkpoints.create!(
      compacted_through_message_id: message.id,
      source_message_count: 1,
      summary_version: 1,
      summary: "draft summary"
    )
    tails = []
    allow(AppEvents).to receive(:broadcast_chat_resource) do |chat_session_id:, payload: nil, **|
      tails << payload.fetch(:messages).as_json if chat_session_id == chat.id && payload&.dig(:action) == "replace_tail"
    end
    perform_turn { event.mark_dismissed!(reason: "No longer relevant") }

    expect(message.reload).to be_deleted
    expect(chat.messages.active.where(role: "assistant")).to be_empty
    expect(ChatContextCheckpoint.exists?(checkpoint.id)).to be(false)
    expect(tails).not_to be_empty
    expect(tails.last.pluck("id")).to include(trigger.id)
    expect(tails.last.pluck("id")).not_to include(message.id)
    expect(chat.reload).to have_attributes(turn_in_flight: false, current_turn_message_id: nil)
    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "No longer relevant")
  end

  it "records an empty successful turn as delivery failure, not dismissal or delivery" do
    perform_turn

    expect(event.reload.delivery_state).to eq("failed")
    expect(event.delivery_error).to include("without a visible response")
    expect(event.dismissed_at).to be_nil
  end
end
