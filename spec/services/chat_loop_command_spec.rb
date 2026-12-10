require "rails_helper"

RSpec.describe ChatLoopCommand, type: :service do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:chat) { ChatSession.create!(user: user) }
  let(:command) { described_class.new(chat_session: chat, user: user) }

  before { clear_enqueued_jobs }

  it "parses immediate, periodic, and control commands" do
    expect(described_class.parse("/loop keep going")).to eq(action: "start", prompt: "keep going", interval_seconds: nil)
    expect(described_class.parse("/loop 5m check CI")).to eq(action: "start", prompt: "check CI", interval_seconds: 300)
    expect(described_class.parse("/loop pause")).to eq(action: "pause", prompt: nil)
    expect(described_class.parse("/loops no")).to be_nil
  end

  it "starts an immediate loop and injects its original prompt and provenance" do
    loop_record = command.call("/loop Check the active work").chat_loop

    message = chat.messages.last
    expect(loop_record).to be_active
    expect(message.content).to include("chat_loop_id" => loop_record.id, "loop_iteration" => 1, "original_prompt" => "Check the active work")
    expect(message.content.fetch("internal_prompt")).to include("Original loop prompt:\nCheck the active work", "Call stop_loop")
    expect(ChatTurnJob).to have_been_enqueued.with(chat.id, message.id)
  end

  it "coalesces periodic ticks while the chat is busy" do
    loop_record = command.call("/loop 5m Check CI").chat_loop
    chat.update!(turn_in_flight: true)
    3.times { ChatLoopScheduler.fire!(loop_record) }

    expect(chat.chat_queued_messages.pending.where("content LIKE ?", "%chat_loop_id%").count).to eq(1)
    expect(loop_record.reload).to be_pending_iteration
  end

  it "pauses, resumes, stops, and replaces loops" do
    first = command.call("/loop first").chat_loop
    command.call("/loop pause")
    expect(first.reload).to be_paused
    command.call("/loop resume")
    expect(first.reload).to be_active
    second = command.call("/loop second").chat_loop
    expect(first.reload).to be_stopped
    command.call("/loop stop")
    expect(second.reload).to be_stopped
    expect(chat.reload.active_loop).to be_nil
  end

  it "rejects sub-minute periodic intervals" do
    expect { command.call("/loop 0m nope") }.to raise_error(ArgumentError, /at least 1m/)
  end
end
