require "rails_helper"

RSpec.describe ChatWakeupFireJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:chat_session) { ChatSession.create!(user: user) }

  def create_wakeup(state: "pending")
    ChatWakeup.create!(
      chat_session: chat_session,
      user: user,
      prompt: "Check JOB-123 and report back.",
      fire_at: 1.minute.ago,
      state: state
    )
  end

  it "runs the wakeup turn and marks the wakeup fired" do
    wakeup = create_wakeup

    expect { described_class.perform_now(wakeup.id) }.to have_enqueued_job(ChatTurnJob)

    expect(chat_session.messages.sole.content).to include("text" => wakeup.prompt, "wakeup_id" => wakeup.id)
    expect(wakeup.reload).to be_fired
  end

  it "skips cancelled wakeups" do
    wakeup = create_wakeup(state: "cancelled")

    expect { described_class.perform_now(wakeup.id) }.not_to have_enqueued_job(ChatTurnJob)
    expect(chat_session.messages).to be_empty

    expect(wakeup.reload).to be_cancelled
  end

  it "locks the chat before the pending wakeup" do
    wakeup = create_wakeup
    locks = []
    allow(ChatSession).to receive(:lock).and_wrap_original do |original, *args|
      locks << :chat
      original.call(*args)
    end
    allow(ChatWakeup).to receive(:pending).and_wrap_original do |original, *args|
      locks << :wakeup
      original.call(*args)
    end

    described_class.perform_now(wakeup.id)

    expect(locks.uniq).to eq([ :chat, :wakeup ])
  end

  it "cancels a still-pending wakeup when its chat was soft-deleted" do
    wakeup = create_wakeup
    chat_session.update_column(:deleted_at, Time.current)

    expect { described_class.perform_now(wakeup.id) }.not_to have_enqueued_job(ChatTurnJob)
    expect(chat_session.messages).to be_empty

    expect(wakeup.reload).to be_cancelled
  end

  it "does not fire the same wakeup twice after it leaves pending" do
    wakeup = create_wakeup
    described_class.perform_now(wakeup.id)
    chat_session.update!(turn_in_flight: false)

    expect { described_class.perform_now(wakeup.id) }.not_to have_enqueued_job(ChatTurnJob)
    expect(chat_session.messages.sole.content).to include("wakeup_id" => wakeup.id)
  end

  it "leaves a wakeup pending while the chat is busy and delivers it after the turn clears" do
    wakeup = create_wakeup
    chat_session.update!(turn_in_flight: true)

    expect {
      described_class.perform_now(wakeup.id)
    }.to have_enqueued_job(described_class).with(wakeup.id).on_queue("control_plane")

    expect(wakeup.reload).to be_pending
    expect(chat_session.messages).to be_empty

    chat_session.update!(turn_in_flight: false)
    described_class.perform_now(wakeup.id)

    expect(wakeup.reload).to be_fired
    expect(chat_session.reload).to be_turn_in_flight
    expect(chat_session.messages.count).to eq(1)
  end

  it "keeps a single retry for a busy chat however many fire jobs arrive for its wakeup" do
    wakeup = create_wakeup
    chat_session.update!(turn_in_flight: true)

    expect {
      3.times { described_class.perform_now(wakeup.id) }
    }.to have_enqueued_job(described_class).with(wakeup.id).exactly(:once)
  end

  it "schedules the next retry when the scheduled retry itself finds the chat still busy" do
    wakeup = create_wakeup
    chat_session.update!(turn_in_flight: true)
    described_class.perform_now(wakeup.id)

    travel ChatWakeup::RETRY_DELAY do
      expect {
        described_class.perform_now(wakeup.id)
      }.to have_enqueued_job(described_class).with(wakeup.id).exactly(:once)
    end
  end

  it "resumes the intended chat exactly once when the fire job is retried" do
    other_chat = ChatSession.create!(user: user)
    wakeup = create_wakeup

    expect {
      described_class.perform_now(wakeup.id)
      described_class.perform_now(wakeup.id)
    }.to change { chat_session.messages.count }.by(1)
      .and have_enqueued_job(ChatTurnJob).exactly(:once)

    message = chat_session.messages.order(:id).last
    expect(message.content).to include("requested_by" => "wakeup", "wakeup_id" => wakeup.id)
    expect(other_chat.messages).to be_empty
    expect(wakeup.reload).to be_fired
  end
end
