require "rails_helper"

RSpec.describe ChatWakeupSweepJob do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:chat_session) { ChatSession.create!(user: user) }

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

  it "leaves a busy chat's wakeup to its scheduled retry instead of starting another" do
    now = Time.zone.parse("2026-12-21 12:00:00 UTC")
    wakeup = create_wakeup(fire_at: now - 5.minutes)
    wakeup.update!(fire_retry_at: now + 10.seconds)
    clear_enqueued_jobs

    described_class.perform_now(now: now)

    expect(ChatWakeupFireJob).not_to have_been_enqueued.with(wakeup.id)
  end

  it "offers the wakeup again once its scheduled retry is overdue and presumed lost" do
    now = Time.zone.parse("2026-12-21 12:00:00 UTC")
    wakeup = create_wakeup(fire_at: now - 5.minutes)
    wakeup.update!(fire_retry_at: now - ChatWakeup::RETRY_LOST_AFTER - 1.second)
    clear_enqueued_jobs

    described_class.perform_now(now: now)

    expect(ChatWakeupFireJob).to have_been_enqueued.with(wakeup.id).once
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
