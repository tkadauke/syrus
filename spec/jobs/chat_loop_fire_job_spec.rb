require "rails_helper"

RSpec.describe ChatLoopFireJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:chat) { ChatSession.create!(user: user) }
  let(:loop_record) do
    chat.chat_loops.create!(
      user: user, prompt: "check again", cadence: "periodic", interval_seconds: 300,
      status: "active", expires_at: 1.day.from_now, next_fire_at: 5.minutes.from_now
    )
  end

  it "ignores a scheduled job superseded by a newer fire time" do
    expect(ChatLoopScheduler).not_to receive(:fire!)

    described_class.perform_now(loop_record.id, 1.minute.ago.iso8601(6))
  end

  it "expires a loop whose safety lifetime has elapsed" do
    loop_record.update!(expires_at: 1.second.ago)

    described_class.perform_now(loop_record.id, loop_record.next_fire_at.iso8601(6))

    expect(loop_record.reload).to be_completed
    expect(loop_record.terminal_reason).to eq("safety_limit_reached")
  end

  it "completes without creating a turn for a deleted chat" do
    chat.update!(deleted_at: Time.current)

    described_class.perform_now(loop_record.id, loop_record.next_fire_at.iso8601(6))

    expect(loop_record.reload).to be_completed
    expect(loop_record.terminal_reason).to eq("chat_unavailable")
    expect(chat.messages).to be_empty
  end
end
