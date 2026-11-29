require "rails_helper"

RSpec.describe "API: Job Live Activities", type: :request do
  let(:user) { Factories.user(email_address: "operator@example.com", password: "supersecret") }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "running", issue_body: "secret prompt") }
  let(:device_token) { "ab" * 32 }
  let(:server_identifier) { "cd" * 32 }
  let!(:device) do
    MobileDevice.register!(user: user, session: nil, attributes: {
      token: device_token, bundle_id: "app.syrus.ios", server_identifier: server_identifier
    })
  end

  before { sign_in_as(user) }

  it "registers and rotates an ActivityKit push token without exposing Job content" do
    params = { activity_id: "activity-1", push_token: "ef" * 32, device_token: device_token, server_identifier: server_identifier }

    expect { post "/api/v1/app/jobs/#{job.id}/live_activity", params: params, as: :json }.to change(LiveActivity, :count).by(1)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body["state"]).to include("phase" => "Running", "terminal" => false)
    expect(response.body).not_to include("secret prompt")

    post "/api/v1/app/jobs/#{job.id}/live_activity", params: params.merge(push_token: "12" * 32), as: :json
    expect(LiveActivity.find_by!(activity_id: "activity-1").push_token).to eq("12" * 32)
  end

  it "rejects another user's Job, device, and server selection" do
    other_job = Factories.job_record
    params = { activity_id: "activity-1", push_token: "ef" * 32, device_token: device_token, server_identifier: server_identifier }
    post "/api/v1/app/jobs/#{other_job.id}/live_activity", params: params, as: :json
    expect(response).to have_http_status(:not_found)

    post "/api/v1/app/jobs/#{job.id}/live_activity", params: params.merge(server_identifier: "00" * 32), as: :json
    expect(response).to have_http_status(:not_found)
  end

  it "expires stale rows, limits active activities, and ends only the caller's activity" do
    3.times do |index|
      LiveActivity.create!(user: user, job: job, mobile_device: device, activity_id: "old-#{index}", push_token: "ef" * 32,
        server_identifier: server_identifier, started_at: (index + 1).hours.ago, stale_at: 1.hour.from_now)
    end
    stale = LiveActivity.create!(user: user, job: job, mobile_device: device, activity_id: "stale", push_token: "ef" * 32,
      server_identifier: server_identifier, started_at: 10.hours.ago, stale_at: 1.minute.ago)

    post "/api/v1/app/jobs/#{job.id}/live_activity", params: {
      activity_id: "new", push_token: "12" * 32, device_token: device_token, server_identifier: server_identifier
    }, as: :json

    expect(user.live_activities.active.count).to eq(3)
    expect(stale.reload.ended_at).to be_present
    delete "/api/v1/app/jobs/#{job.id}/live_activity", params: { activity_id: "new" }, as: :json
    expect(response).to have_http_status(:no_content)
    expect(LiveActivity.find_by!(activity_id: "new").ended_at).to be_present
  end
end
