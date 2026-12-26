require "rails_helper"

RSpec.describe "API: /api/v1/admin/provider_probes", type: :request do
  def auth(token) = { "Authorization" => "Bearer #{token}" }
  def parse_body = JSON.parse(response.body)

  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user(admin: false) }

  it "requires authentication and admin access" do
    post "/api/v1/admin/provider_probes", params: { provider_probe: { provider: "codex", worker_os: "linux" } }
    expect(response).to have_http_status(:unauthorized)

    post "/api/v1/admin/provider_probes", params: { provider_probe: { provider: "codex", worker_os: "linux" } }, headers: auth(user.generate_api_token!)
    expect(response).to have_http_status(:forbidden)
  end

  it "creates and enqueues a probe without workflow records" do
    allow(ProviderProbeJob).to receive(:enqueue)
    counts = [ Job.count, Workflow.count, Step.count, Run.count ]

    post "/api/v1/admin/provider_probes",
      params: { provider_probe: { provider: "codex", worker_os: "linux" } },
      headers: auth(admin.generate_api_token!)

    expect(response).to have_http_status(:accepted)
    probe = ProviderProbe.find(parse_body.dig("provider_probe", "id"))
    expect(probe).to have_attributes(provider: "codex", worker_os: "linux", state: "queued", user: admin)
    expect(ProviderProbeJob).to have_received(:enqueue).with(probe)
    expect([ Job.count, Workflow.count, Step.count, Run.count ]).to eq(counts)
  end

  it "returns a typed completed result owned by the caller" do
    probe = ProviderProbe.create!(user: admin, provider: "codex", worker_os: "macos", state: "completed",
      result_code: "provider_error", provider_error_code: "authentication_error")

    get "/api/v1/admin/provider_probes/#{probe.id}", headers: auth(admin.generate_api_token!)

    expect(response).to have_http_status(:ok)
    expect(parse_body.fetch("provider_probe")).to include(
      "id" => probe.id, "state" => "completed", "result" => "provider_error",
      "provider_error" => { "code" => "authentication_error" }
    )
  end

  it "rejects unsupported providers and worker operating systems" do
    allow(ProviderProbeJob).to receive(:enqueue)
    post "/api/v1/admin/provider_probes",
      params: { provider_probe: { provider: "unknown", worker_os: "windows" } },
      headers: auth(admin.generate_api_token!)

    expect(response).to have_http_status(:unprocessable_content)
    expect(ProviderProbeJob).not_to have_received(:enqueue)
  end
end
