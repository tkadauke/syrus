require "rails_helper"

RSpec.describe ChatWakeupSweepJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:chat_session) { ChatSession.create!(user: user) }

  def create_wakeup(fire_at:, state: "pending")
    ChatWakeup.create!(
      chat_session: chat_session,
      user: user,
      prompt: "Check the pending work.",
      fire_at: fire_at,
      state: state
    )
  end

  before do
    clear_enqueued_jobs
  end

  it "re-enqueues every overdue pending wakeup after its original job is lost" do
    now = Time.zone.parse("2026-12-21 12:00:00 UTC")
    overdue = create_wakeup(fire_at: now - 1.minute)
    create_wakeup(fire_at: now + 1.minute)
    create_wakeup(fire_at: now - 1.minute, state: "cancelled")
    clear_enqueued_jobs

    described_class.perform_now(now: now)

    expect(ChatWakeupFireJob).to have_been_enqueued.with(overdue.id).once
  end

  it "is registered as a recurring control-plane sweep" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).fetch("default")

    expect(config.fetch("sweep_chat_wakeups")).to eq(
      "class" => "ChatWakeupSweepJob",
      "queue" => "control_plane",
      "schedule" => "every minute"
    )
  end
end
