require "rails_helper"

RSpec.describe LiveActivities::Delivery do
  let(:user) { Factories.user }
  let(:job) { Factories.job_record(user: user, state: "running") }
  let(:device) do
    MobileDevice.register!(user: user, session: nil, attributes: {
      token: "ab" * 32, bundle_id: "app.syrus.ios", server_identifier: "cd" * 32
    })
  end
  let(:activity) do
    LiveActivity.create!(user: user, job: job, mobile_device: device, activity_id: "activity-1",
      push_token: "ef" * 32, server_identifier: device.server_identifier,
      started_at: 1.hour.ago, stale_at: 7.hours.from_now)
  end
  let(:client) { instance_double(Apns::Client, configured?: true) }

  it "delivers updates without ending an active activity" do
    travel_to Time.zone.parse("2026-11-29 12:00:00") do
      allow(client).to receive(:deliver_live_activity).and_return(Apns::Client::Result.new(status: 200))

      expect(described_class.new(activity, client: client).call).to be_success

      expect(client).to have_received(:deliver_live_activity).with(
        activity: activity,
        payload: { aps: hash_including(
          timestamp: Time.current.to_i,
          event: "update",
          "content-state": hash_including(phase: "Running", terminal: false),
          "dismissal-date": 5.minutes.from_now.to_i
        ) }
      )
      expect(activity.reload).to have_attributes(last_state: "running", ended_at: nil)
    end
  end

  it "sends an end event and records terminal cleanup after successful delivery" do
    job.update!(state: "failed")
    allow(client).to receive(:deliver_live_activity).and_return(Apns::Client::Result.new(status: 200))

    described_class.new(activity, client: client).call

    expect(client).to have_received(:deliver_live_activity).with(
      activity: activity,
      payload: { aps: hash_including(event: "end", "content-state": hash_including(terminal: true)) }
    )
    expect(activity.reload).to have_attributes(last_state: "failed")
    expect(activity.ended_at).to be_present
  end

  it "ends invalid tokens but keeps transient delivery failures active" do
    allow(client).to receive(:deliver_live_activity).and_return(
      Apns::Client::Result.new(status: 500, reason: "InternalServerError"),
      Apns::Client::Result.new(status: 410, reason: "Unregistered")
    )

    described_class.new(activity, client: client).call
    expect(activity.reload.ended_at).to be_nil

    described_class.new(activity, client: client).call
    expect(activity.reload.ended_at).to be_present
  end
end
