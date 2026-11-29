require "rails_helper"

RSpec.describe LiveActivities::Delivery do
  let(:now) { Time.utc(2026, 11, 29, 12) }
  let(:started_at) { Time.utc(2001, 1, 1, 0, 2, 3) }
  let(:job) { double("Job", state: "running", start_blocked_reason: nil, closure_reason: nil) }
  let(:activity) do
    instance_double(LiveActivity, job:, expires_at: 1.hour.from_now(now), started_at:,
      update!: true, end!: true)
  end
  let(:client) { instance_double(Apns::Client) }

  def result(status:, reason: nil)
    Apns::Client::Result.new(status:, reason:)
  end

  it "sends ActivityKit dates relative to Apple's reference date and records a successful update" do
    allow(client).to receive(:deliver_live_activity).and_return(result(status: 200))

    described_class.new(client:, clock: -> { now }).call(activity)

    expect(client).to have_received(:deliver_live_activity).with(
      activity:,
      payload: { aps: {
        timestamp: now.to_i,
        event: "update",
        "content-state": { phase: "Running", outcome: nil, "started-at": 123.0 }
      } }
    )
    expect(activity).to have_received(:update!).with(last_state: "running", ended_at: nil)
  end

  it "ends a terminal activity after a successful final delivery" do
    allow(job).to receive_messages(state: "closed", closure_reason: "pr_merged")
    allow(client).to receive(:deliver_live_activity).and_return(result(status: 200))

    described_class.new(client:, clock: -> { now }).call(activity)

    expect(client).to have_received(:deliver_live_activity).with(activity:, payload: { aps: hash_including(
      event: "end", "dismissal-date": (now + 1.hour).to_i,
      "content-state": hash_including(phase: "Completed", outcome: "completed")
    ) })
    expect(activity).to have_received(:update!).with(last_state: "closed", ended_at: now)
  end

  it "ends an expired activity without contacting APNs" do
    allow(activity).to receive(:expires_at).and_return(now)

    expect(client).not_to receive(:deliver_live_activity)
    described_class.new(client:, clock: -> { now }).call(activity)

    expect(activity).to have_received(:end!)
  end

  it "ends an activity whose push token APNs rejects" do
    allow(client).to receive(:deliver_live_activity).and_return(result(status: 410, reason: "Unregistered"))

    described_class.new(client:, clock: -> { now }).call(activity)

    expect(activity).to have_received(:end!)
    expect(activity).not_to have_received(:update!)
  end

  it "leaves an activity active after a transient APNs failure" do
    allow(client).to receive(:deliver_live_activity).and_return(result(status: 500, reason: "InternalServerError"))

    described_class.new(client:, clock: -> { now }).call(activity)

    expect(activity).not_to have_received(:end!)
    expect(activity).not_to have_received(:update!)
  end
end
