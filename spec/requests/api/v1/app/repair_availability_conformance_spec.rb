require "rails_helper"

RSpec.describe "Job repair availability conformance", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:, auto_merge_enabled: true) }

  before { sign_in_as(user) }

  def payload(job)
    get "/api/v1/app/jobs/#{job.id}", as: :json
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)
  end

  it "offers approval for the same revision the executor accepts" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    body = payload(job)
    revision = body.dig("job", "entity_revision")

    expect(body.dig("actions", "repair_availability", "approve")).to include(
      "status" => "available", "available" => true
    )

    post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: revision }, as: :json

    expect(response).to have_http_status(:ok)
  end

  it "refuses approval after the offered revision becomes stale" do
    job = Factories.job_record(user:, repository:, state: "implemented")
    revision = payload(job).dig("job", "entity_revision")
    job.update!(branch_name: "changed-after-offer")

    post "/api/v1/app/jobs/#{job.id}/approve", params: { expected_revision: revision }, as: :json

    expect(response).to have_http_status(:conflict)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("approval_revision_mismatch")
  end

  it "serializes a typed entry for every repair operation" do
    job = Factories.job_record(user:, repository:)
    entries = payload(job).dig("actions", "repair_availability")

    expect(entries.keys).to match_array(Repairs::Availability::OPERATIONS)
    expect(entries.values).to all(include("operation", "status", "available", "message"))
  end
end
