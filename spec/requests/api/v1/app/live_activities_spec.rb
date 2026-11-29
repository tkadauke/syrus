require "rails_helper"

RSpec.describe "API: /api/v1/app/live_activities", type: :request do
  let(:user) { Factories.user(email_address: "live@example.com", password: "supersecret") }
  let(:job) { Factories.job_record(user: user) }
  let!(:device) do
    MobileDevice.create!(user: user, platform: "ios", token: "ab" * 32, bundle_id: "app.syrus.ios",
      apns_environment: "sandbox", server_identifier: "1" * 64, last_registered_at: Time.current)
  end

  before do
    user
    post "/api/v1/app/auth/session", params: { email_address: "live@example.com", password: "supersecret" }, as: :json
  end

  it "registers and ends an activity belonging to the signed-in user" do
    post "/api/v1/app/live_activities", params: {
      job_id: job.id, activity_id: "activity-1", push_token: "cd" * 32, server_identifier: "1" * 64
    }, as: :json

    expect(response).to have_http_status(:created)
    activity = LiveActivity.find_by!(activity_id: "activity-1")
    expect(activity).to have_attributes(user: user, job: job, mobile_device: device)

    post "/api/v1/app/live_activities", params: {
      job_id: job.id, activity_id: "activity-1", push_token: "de" * 32, server_identifier: "1" * 64
    }, as: :json
    expect(response).to have_http_status(:ok)
    expect(activity.reload.push_token).to eq("de" * 32)

    delete "/api/v1/app/live_activities/activity-1", as: :json
    expect(response).to have_http_status(:no_content)
    expect(activity.reload.ended_at).to be_present
  end

  it "does not allow a user to end another user's activity" do
    other = Factories.user
    other_device = MobileDevice.register!(user: other, session: nil, attributes: { token: "ef" * 32, bundle_id: "app.syrus.ios" })
    LiveActivity.create!(user: other, job: Factories.job_record(user: other), mobile_device: other_device,
      activity_id: "activity-2", push_token: "12" * 32, started_at: Time.current, expires_at: 1.hour.from_now)
    delete "/api/v1/app/live_activities/activity-2", as: :json
    expect(response).to have_http_status(:not_found)
  end
end
