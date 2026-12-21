require "rails_helper"

RSpec.describe "API: /api/v1/admin/overview", type: :request do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }

  let!(:admin) { Factories.user(admin: true) }
  let!(:admin_token) { admin.generate_api_token! }
  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def parse_body = JSON.parse(response.body)

  before do
    clear_solid_queue_test_tables!
    Rails.cache.clear
  end

  describe "GET /api/v1/admin/overview" do
    it "401s without a token" do
      get "/api/v1/admin/overview"
      expect(response).to have_http_status(:unauthorized)
      expect(parse_body.first).to eq([ "v", ApiVersion::CURRENT ])
    end

    it "returns the tile-shaped rollup as JSON" do
      get "/api/v1/admin/overview", headers: auth
      expect(response).to be_successful
      body = parse_body
      expect(body.keys.first).to eq("v")
      expect(body.fetch("v")).to eq(ApiVersion::CURRENT)
      expect(body).to have_key("active_runs")
      expect(body).to have_key("queued_runs")
      expect(body).to have_key("recent_failures_24h")
      expect(body).to have_key("github_rate_limits")
      expect(body).to have_key("github_api_blocked_users")
      expect(body).to have_key("provider_circuits")
      expect(body).to have_key("agent_session_capture_rate")
      expect(body).to have_key("data_root_disk_usage")
      expect(body).to have_key("active_storage")
      expect(body).to have_key("worker_health")
      expect(body).not_to have_key("resource_admission")
      expect(body).not_to have_key("chat_scoped_events")
      expect(body).not_to have_key("provider_session_capture_rate")
      expect(body).to have_key("workers")
      expect(body).to have_key("recurring")
      expect(body["recurring"]).to include("count" => 0)
      expect(body["recurring"]).not_to have_key("overdue")
      expect(body).not_to have_key("stuck")
      expect(body).not_to have_key("stuck_pagination")
      expect(body).not_to have_key("stuck_snapshot")
    end

    it "surfaces transient Active Storage outages" do
      allow(StorageConnectivity).to receive(:check).and_return(
        StorageConnectivity::Result.new(
          available: false,
          service: "minio",
          error_class: "Errno::ECONNREFUSED",
          message: "Connection refused - minio:9000"
        )
      )

      get "/api/v1/admin/overview", headers: auth

      expect(parse_body["active_storage"]).to include(
        "available" => false,
        "service" => "minio",
        "error_class" => "Errno::ECONNREFUSED"
      )
    end

    it "reports Codex-backed captured sessions under the agent-neutral key" do
      job = Factories.job(user: admin)
      run = job.initial_run
      run.update!(state: "succeeded", agent_provider: "codex", finished_at: Time.current)
      run.step.update!(kind: "implement")
      ProviderSession.create!(resumable: run, provider: "codex",
                            session_id: "codex-thread", transcript_jsonl: "{}\n")

      get "/api/v1/admin/overview", headers: auth

      expect(parse_body["agent_session_capture_rate"]).to eq(
        "total" => 1,
        "captured" => 1,
        "rate" => 1.0
      )
      expect(parse_body).not_to have_key("provider_session_capture_rate")
    end

    it "does not read the stuck cache from the overview hot path" do
      job = Factories.job(user: admin)
      run = job.initial_run
      run.update_columns(state: "running",
                         started_at: 10.minutes.ago,
                         last_heartbeat_at: 10.minutes.ago)
      allow(Admin::StuckItemsCache).to receive(:read).and_call_original

      get "/api/v1/admin/overview", headers: auth

      expect(response).to be_successful
      expect(parse_body).not_to include("stuck", "stuck_pagination", "stuck_snapshot")
      expect(Admin::StuckItemsCache).not_to have_received(:read)
    end

    it "does not run a live stuck reconciliation from the overview hot path" do
      allow(WorkEngine::Reconciler).to receive(:call).and_raise("overview should use the cache")
      allow(Admin::StuckItemsCache).to receive(:read).and_return(Admin::StuckItemsCache.empty_snapshot)

      get "/api/v1/admin/overview", headers: auth

      expect(response).to be_successful
      body = parse_body
      expect(body).not_to include("stuck", "stuck_pagination", "stuck_snapshot")
      expect(Admin::StuckItemsCache).not_to have_received(:read)
    end

    it "surfaces an old queued workflow whose first Run was never created" do
      job = Factories.job_record(user: admin, state: "landing")
      workflow = Workflow.create!(job: job, trigger_kind: "auto_merge")
      workflow.update_columns(
        created_at: (ReapStaleRunsJob::ORPHAN_RUN_GRACE_PERIOD + 1.minute).ago,
        updated_at: (ReapStaleRunsJob::ORPHAN_RUN_GRACE_PERIOD + 1.minute).ago
      )
      attach_work_unit(workflow, state: "queued")
      Step.create!(workflow: workflow, kind: "mergeability_preflight", position: 0)

      get "/api/v1/admin/stuck", headers: auth

      item = parse_body["items"].find { |row| row["workflow_id"] == workflow.id }
      expect(item).to include(
        "kind" => "queued_workflow_without_first_run",
        "severity" => "alarm",
        "job_id" => job.id,
        "workflow_trigger_kind" => "auto_merge",
        "step_kind" => "mergeability_preflight"
      )
    end

    it "surfaces users whose GitHub API access is blocked" do
      blocked = Factories.user(email_address: "blocked@example.com",
                               gh_api_blocked_at: Time.current,
                               gh_api_blocked_reason: "API rate limit exceeded",
                               gh_rate_limit_remaining: 0,
                               gh_rate_limit_limit: 5_000,
                               gh_rate_limit_resource: "core")

      get "/api/v1/admin/overview", headers: auth
      row = parse_body["github_api_blocked_users"].find { |u| u["id"] == blocked.id }

      expect(row).to include(
        "email" => "blocked@example.com",
        "reason" => "API rate limit exceeded"
      )
      expect(row["rate_limit"]).to include(
        "remaining" => 0,
        "limit" => 5_000,
        "resource" => "core"
      )
    end

    it "surfaces open provider circuits" do
      repository = Factories.repository(user: admin)
      5.times do |index|
        job = Factories.job(repository: repository, issue_number: index + 1, agent_provider: "codex")
        Run.create!(
          job: job,
          step: job.latest_workflow.first_step,
          trigger_kind: "initial",
          state: "failed",
          agent_provider: "codex",
          agent_outcome: "provider_transient",
          finished_at: 1.minute.ago
        )
      end

      get "/api/v1/admin/overview", headers: auth

      circuit = parse_body["provider_circuits"].find { |row| row["provider"] == "codex" }
      expect(circuit).to include(
        "open" => true,
        "failure_count" => 5,
        "job_count" => 5
      )
    end

    it "includes worker data-root disk detail" do
      snapshot = instance_double(
        DataRootDiskUsage::Snapshot,
        as_json: {
          path: "/syrus-home/.syrus",
          filesystem: "/dev/pvc",
          total_bytes: 100.gigabytes,
          used_bytes: 90.gigabytes,
          available_bytes: 10.gigabytes,
          used_percent: 90,
          mounted_on: "/syrus-home",
          observed_at: "2026-06-05T12:00:00Z",
          level: "warning"
        }
      )
      allow(DataRootDiskUsage).to receive(:current).and_return(snapshot)

      get "/api/v1/admin/overview", headers: auth

      expect(parse_body["data_root_disk_usage"]).to include(
        "path" => "/syrus-home/.syrus",
        "available_bytes" => 10.gigabytes,
        "used_percent" => 90,
        "level" => "warning"
      )
    end

    it "includes current worker health and recent trend summaries" do
      instance = InstanceVersion.create!(hostname: "syrus-worker-a", role: "worker", version: "abc123",
                                         started_at: 5.minutes.ago, last_heartbeat_at: 10.seconds.ago)
      WorkerHostHealthSample.create!(hostname: instance.hostname, role: "worker", version: "abc123",
                                     observed_at: 2.minutes.ago,
                                     cpu_used_percent: 92.5,
                                     memory_used_percent: 70,
                                     data_root_used_percent: 60)

      get "/api/v1/admin/overview", headers: auth

      health = parse_body["worker_health"]
      expect(health.dig("current", 0)).to include(
        "hostname" => "syrus-worker-a",
        "health" => include("level" => "warning")
      )
      expect(health["hosts"]).to eq([])
    end

    it "includes resource admission diagnostics" do
      job = Factories.job_record(user: admin, state: "queued", issue_title: "Admission wait")
      workflow = Workflow.create!(job: job, user: admin, trigger_kind: "initial", agent_provider: "codex", state: "queued")
      workflow.update!(artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_at" => 1.minute.ago.iso8601,
        "start_blocked_next_check_at" => 9.minutes.from_now.iso8601,
        "start_blocked_details" => {
          "action" => "delay_until",
          "reason" => "predicted_budget_pressure_high",
          "pressure" => {
            "candidate" => {
              "predicted_command_cost" => {
                "duration_seconds" => 900,
                "cpu_pressure" => 70.0
              }
            }
          }
        }
      })
      attach_work_unit(
        workflow,
        state: "blocked",
        blocked_reason: "admission_control",
        blocked_details: workflow.artifacts.fetch("start_blocked_details"),
        blocked_until: Time.iso8601(workflow.artifacts.fetch("start_blocked_next_check_at"))
      )

      get "/api/v1/admin/overview", params: { page: "resource_admission" }, headers: auth

      diagnostics = parse_body.fetch("resource_admission")
      expect(diagnostics.fetch("delayed_work").first).to include(
        "workflow_id" => workflow.id,
        "job_id" => job.id,
        "reason" => "predicted_budget_pressure_high",
        "action" => "delay_until"
      )
      expect(diagnostics.fetch("delayed_work").first.fetch("estimated_remaining_cost")).to include(
        "duration_seconds" => 900,
        "cpu_pressure" => 70.0
      )
    end
  end

  describe "GET /api/v1/admin/stuck" do
    it "returns the same items the overview's stuck array does, but standalone" do
      job = Factories.job(user: admin)
      run = job.initial_run
      run.update_columns(state: "running",
                         started_at: 10.minutes.ago,
                         last_heartbeat_at: 10.minutes.ago)
      get "/api/v1/admin/stuck", headers: auth
      expect(response).to be_successful
      items = parse_body["items"]
      expect(items.first["kind"]).to eq("running_run_without_live_worker_evidence")
      expect(items.first["severity"]).to eq("alarm")
    end
  end
end
