require "rails_helper"

RSpec.describe "live chat event turn disposition" do
  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }
  let(:event) do
    ChatScopedEvent.create!(chat_session: chat, source_kind: "job_implemented", payload: { "job_id" => 12 },
      delivery_kind: "deterministic", delivery_state: "enqueued", evaluator_state: "completed")
  end
  let(:trigger) { chat.messages.create!(role: "system", content: { "text" => "Outcome", "scoped_event_id" => event.id }) }

  def turn_job
    ChatTurnJob.new.tap do |instance|
      instance.instance_variable_set(:@chat, chat)
      instance.instance_variable_set(:@user_message, trigger)
      instance.instance_variable_set(:@scoped_event, event)
      instance.instance_variable_set(:@current_assistant_content, [])
      instance.instance_variable_set(:@scoped_event_assistant_message_ids,
        chat.messages.active.where(role: "assistant").where("id > ?", trigger.id).pluck(:id))
    end
  end

  it "records visible delivery against the assistant message" do
    trigger
    message = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "The Job is ready." } ])

    turn_job.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

    expect(event.reload).to have_attributes(delivery_state: "delivered", chat_message_id: message.id)
  end

  it "removes assistant output after explicit dismissal and releases the turn slot normally" do
    chat.update!(turn_in_flight: true, current_turn_message_id: trigger.id)
    message = chat.messages.create!(role: "assistant", content: [ { "type" => "text", "text" => "draft" } ])
    checkpoint = chat.context_checkpoints.create!(
      compacted_through_message_id: message.id,
      source_message_count: 1,
      summary_version: 1,
      summary: "draft summary"
    )
    allow(AppEvents).to receive(:broadcast_chat_resource)
    event.mark_dismissed!(reason: "No longer relevant")
    instance = turn_job

    instance.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))
    chat.end_turn_for!(trigger)

    expect(message.reload).to be_deleted
    expect(chat.messages.active.where(role: "assistant")).to be_empty
    expect(ChatContextCheckpoint.exists?(checkpoint.id)).to be(false)
    expect(AppEvents).to have_received(:broadcast_chat_resource).with(hash_including(
      chat_session_id: chat.id,
      payload: hash_including(action: "replace_tail")
    ))
    expect(chat.reload).to have_attributes(turn_in_flight: false, current_turn_message_id: nil)
    expect(event.reload).to have_attributes(delivery_state: "dismissed", dismissal_reason: "No longer relevant")
  end

  it "records an empty successful turn as delivery failure, not dismissal or delivery" do
    turn_job.send(:finalize_scoped_event_delivery!, instance_double("result", success?: true))

    expect(event.reload.delivery_state).to eq("failed")
    expect(event.delivery_error).to include("without a visible response")
    expect(event.dismissed_at).to be_nil
  end
end
