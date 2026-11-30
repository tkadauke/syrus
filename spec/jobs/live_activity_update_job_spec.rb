require "rails_helper"

RSpec.describe LiveActivityUpdateJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:job) { Factories.job_record(user:) }
  let(:device) do
    MobileDevice.register!(user:, session: nil, attributes: { token: "ab" * 32, bundle_id: "app.syrus.ios" })
  end

  def activity_for(job:, activity_id:, expires_at: 1.hour.from_now, ended_at: nil)
    LiveActivity.create!(user:, job:, mobile_device: device, activity_id:, push_token: "cd" * 32,
      started_at: Time.current, expires_at:, ended_at:)
  end

  it "delivers only active activities for the requested Job" do
    active = activity_for(job:, activity_id: "active")
    activity_for(job:, activity_id: "expired", expires_at: 1.minute.ago)
    activity_for(job:, activity_id: "ended", ended_at: Time.current)
    activity_for(job: Factories.job_record(user:), activity_id: "other")
    delivery = instance_double(LiveActivities::Delivery, call: nil)
    allow(LiveActivities::Delivery).to receive(:new).and_return(delivery)

    described_class.perform_now(job.id)

    expect(delivery).to have_received(:call).once.with(active)
  end

  it "does not enqueue an update when unrelated Job attributes change" do
    activity_for(job:, activity_id: "active")

    expect { job.update!(issue_title: "Updated title") }
      .not_to have_enqueued_job(described_class)
  end
end
