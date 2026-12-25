require "rails_helper"

RSpec.describe "API: /api/v1/admin/provider_probes", type: :request do
  include ActiveJob::TestHelper

  let!(:admin) { Factories.user }
  let(:auth) { { "Authorization" => "Bearer #{admin.generate_api_token!}" } }
  let(:plain_auth) { { "Authorization" => "Bearer #{Factories.user.generate_api_token!}" } }
  let(:provider) { "claude" }

  before do
    allow(ProviderProbes::WorkerQueue).to receive(:live?).and_return(true)
    allow(ActiveJob::Base).to receive(:queue_adapter).and_return(ActiveJob::QueueAdapters::TestAdapter.new)
  end

  describe "auth" do
    it "401s without a token and 403s for non-admins on both endpoints" do
      probe = ProviderProbe.request!(provider: provider, worker_os: "linux", requested_by: admin)

      post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "linux" }
      expect(response).to have_http_status(:unauthorized)
      get "/api/v1/admin/provider_probes/#{probe.id}"
      expect(response).to have_http_status(:unauthorized)

      post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "linux" }, headers: plain_auth
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/admin/provider_probes/#{probe.id}", headers: plain_auth
      expect(response).to have_http_status(:forbidden)
      expect(ProviderProbe.count).to eq(1)
    end
  end

  describe "POST /api/v1/admin/provider_probes" do
    it "creates a probe, returns its id and enqueues it on the queue of the requested OS" do
      expect {
        post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "macos" }, headers: auth
      }.to change(ProviderProbe, :count).by(1)

      expect(response).to have_http_status(:accepted)
      body = JSON.parse(response.body)
      probe = ProviderProbe.find(body.fetch("id"))
      expect(body).to include("provider" => provider, "worker_os" => "macos", "status" => "queued", "result" => nil)
      expect(probe.requested_by).to eq(admin)
      enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.last
      expect(enqueued).to include("job_class" => "ProviderProbeJob", "queue_name" => "runs-macos-arm64")
      expect(enqueued["arguments"]).to eq([ probe.id ])
    end

    it "uses the base runs queue for linux" do
      post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "linux" }, headers: auth

      expect(ActiveJob::Base.queue_adapter.enqueued_jobs.last).to include("queue_name" => "runs")
    end

    it "never creates a Job, Workflow, Step or Run" do
      expect {
        post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "linux" }, headers: auth
      }.not_to change { [ Job.count, Workflow.count, Step.count, Run.count ] }
    end

    it "rejects an unknown provider" do
      post "/api/v1/admin/provider_probes", params: { provider: "nope", worker_os: "linux" }, headers: auth

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("invalid_provider")
      expect(ProviderProbe.count).to eq(0)
    end

    it "rejects an unsupported worker OS" do
      post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "plan9" }, headers: auth

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("invalid_worker_os")
    end

    it "rejects a request when no live worker serves the OS" do
      allow(ProviderProbes::WorkerQueue).to receive(:live?).with("macos").and_return(false)

      post "/api/v1/admin/provider_probes", params: { provider: provider, worker_os: "macos" }, headers: auth

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("no_capable_worker")
      expect(ProviderProbe.count).to eq(0)
    end
  end

  describe "GET /api/v1/admin/provider_probes/:id" do
    it "returns a queued probe with no result yet" do
      probe = ProviderProbe.request!(provider: provider, worker_os: "linux", requested_by: admin)

      get "/api/v1/admin/provider_probes/#{probe.id}", headers: auth

      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)).to include("id" => probe.id, "status" => "queued", "result" => nil, "code" => nil)
    end

    ProviderProbe::RESULTS.each do |result|
      it "returns the typed result #{result} with its code" do
        probe = ProviderProbe.request!(provider: provider, worker_os: "linux", requested_by: admin)
        code = %w[start_failed provider_error].include?(result) ? "some_code" : nil
        probe.complete!(result: result, code: code, details: { "tool_calls" => 0 })

        get "/api/v1/admin/provider_probes/#{probe.id}", headers: auth

        expect(JSON.parse(response.body)).to include("status" => "completed", "result" => result, "code" => code,
                                                     "details" => { "tool_calls" => 0 })
      end
    end

    it "resolves an overdue unfinished probe to timeout" do
      probe = ProviderProbe.request!(provider: provider, worker_os: "linux", requested_by: admin)
      probe.update_columns(expires_at: 1.minute.ago)

      get "/api/v1/admin/provider_probes/#{probe.id}", headers: auth

      expect(JSON.parse(response.body)).to include("status" => "completed", "result" => "timeout", "code" => "deadline_exceeded")
    end

    it "404s for an unknown id" do
      get "/api/v1/admin/provider_probes/0", headers: auth

      expect(response).to have_http_status(:not_found)
    end
  end
end
