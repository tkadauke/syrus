require "rails_helper"

RSpec.describe ChatSession::WakeupTurn do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:chat_session) { ChatSession.create!(user: user, title: "Planning") }
  let(:wakeup) do
    ChatWakeup.create!(
      chat_session: chat_session,
      user: user,
      prompt: "Check JOB-123 and reschedule if it is not done.",
      fire_at: 5.minutes.from_now,
      metadata: {
        "scoped_event_wakeup" => true,
        "scoped_event_id" => 123
      }
    )
  end

  before do
    clear_enqueued_jobs
  end

  it "creates a traceable wakeup message and enqueues the normal chat turn" do
    message = described_class.new(wakeup).run

    expect(message).to have_attributes(role: "system", chat_session: chat_session)
    expect(message.content).to include(
      "text" => "Check JOB-123 and reschedule if it is not done.",
      "requested_by" => "wakeup",
      "wakeup_id" => wakeup.id,
      "scoped_event_wakeup" => true,
      "scoped_event_id" => 123
    )
    expect(chat_session.reload.last_message_at).to be_present
    expect(chat_session).to be_turn_in_flight
    expect(ChatTurnJob).to have_been_enqueued.with(chat_session.id, message.id).on_queue("chat")
  end

  it "does not create a message or enqueue a turn for a soft-deleted chat" do
    wakeup
    chat_session.update_column(:deleted_at, Time.current)

    expect {
      expect(described_class.new(wakeup).run).to be_nil
    }.not_to change(ChatMessage, :count)
    expect(ChatTurnJob).not_to have_been_enqueued
  end

  it "keeps ordinary scheduled wakeups as visible automation messages" do
    ordinary_wakeup = ChatWakeup.create!(
      chat_session: chat_session,
      user: user,
      prompt: "Remind me to check the release.",
      fire_at: 5.minutes.from_now,
      metadata: {}
    )

    message = described_class.new(ordinary_wakeup).run

    expect(message).to have_attributes(role: "system", chat_session: chat_session)
    expect(message.content).to include(
      "text" => "Remind me to check the release.",
      "requested_by" => "wakeup",
      "wakeup_id" => ordinary_wakeup.id
    )
    expect(chat_session.reload).to be_turn_in_flight
    expect(ChatTurnJob).to have_been_enqueued.with(chat_session.id, message.id).on_queue("chat")
  end

  it "preserves the existing cross-chat relay role and provenance" do
    cross_chat_wakeup = ChatWakeup.create!(
      chat_session: chat_session,
      user: user,
      prompt: "Please check this from another chat.",
      fire_at: 5.minutes.from_now,
      metadata: {
        "requested_by" => "cross_chat",
        "origin_chat_session_id" => 123,
        "thread_id" => 456
      }
    )

    message = described_class.new(cross_chat_wakeup).run

    expect(message).to have_attributes(role: "user", chat_session: chat_session)
    expect(message.content).to include(
      "text" => "Please check this from another chat.",
      "requested_by" => "cross_chat",
      "wakeup_id" => cross_chat_wakeup.id,
      "origin_chat_session_id" => 123,
      "thread_id" => 456
    )
  end
end
