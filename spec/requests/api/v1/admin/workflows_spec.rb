require "rails_helper"

RSpec.describe "API: /api/v1/admin/workflows/:id/*", type: :request do
  let(:admin) { Factories.user }
  let(:admin_token) { admin.generate_api_token! }
  let(:job) { Factories.job(user: admin) }
  let(:workflow) { job.workflows.last }

  def auth = { "Authorization" => "Bearer #{admin_token}" }
  def parse_body = JSON.parse(response.body)

  describe "POST /workflows/:id/retry_step" do
    before do
      # Set up a failed second step (summarize) on the workflow.
      summarize_step = workflow.steps.find_by(kind: "summarize")
      summarize_step.runs.create!(job: job, trigger_kind: "initial",
                                  state: "failed",
                                  started_at: 1.minute.ago,
                                  finished_at: Time.current,
                                  agent_outcome: "error_max_turns")
      summarize_step.update!(state: "failed",
                             started_at: 1.minute.ago, finished_at: Time.current)
      workflow.update!(state: "failed",
                       started_at: 1.minute.ago, finished_at: Time.current)
    end

    it "401s without a token" do
      post "/api/v1/admin/workflows/#{workflow.id}/retry_step"
      expect(response).to have_http_status(:unauthorized)
    end

    it "reopens workflow + step and creates a fresh run on the failed step" do
      summarize_step = workflow.steps.find_by(kind: "summarize")
      expect {
        post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth
      }.to change { summarize_step.runs.count }.by(1)
        .and change(RecoveryIntervention, :count).by(1)

      expect(response).to be_successful
      body = parse_body
      expect(body["ok"]).to be true
      expect(body["workflow_id"]).to eq(workflow.id)
      expect(body["step_id"]).to eq(summarize_step.id)
      expect(body["new_run_id"]).to be_present

      expect(workflow.reload.state).to eq("running")
      expect(job.reload.state).to eq("running")
      expect(summarize_step.reload.state).to eq("queued")
      expect(RecoveryIntervention.last).to have_attributes(
        job:, source_workflow: workflow, resulting_workflow: workflow,
        resulting_step: summarize_step, actor_type: "operator", actor_id: admin.id,
        origin: "admin_api", action: "repair", recovery_mode: "failed_step"
      )
    end

    # Regression: retry_context reached the intervention record but not the
    # retry mode, so a failure whose recovery requires guidance (a grader loop
    # that stopped for no measurable progress) was refused even with it.
    context "when the failure's recovery requires guidance" do
      before do
        allow_any_instance_of(RetryJobs::Modes::FailedStep).to receive(:guidance_required?).and_return(true)
      end

      it "refuses without retry_context" do
        post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth

        expect(response).to have_http_status(:unprocessable_content)
        expect(parse_body.dig("error", "code")).to eq("retry_failed_step_unavailable")
      end

      it "retries with the guidance given as retry_context" do
        post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth,
             params: { retry_context: "Only the German locale string is wrong; regrade." }

        expect(response).to be_successful
        expect(parse_body["ok"]).to be true
        expect(workflow.reload.state).to eq("running")
      end
    end

    it "preserves the workflow agent provider on the retry run" do
      workflow.update!(agent_provider: "codex")

      post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth

      summarize_step = workflow.steps.find_by(kind: "summarize")
      expect(summarize_step.runs.order(:created_at).last.agent_provider).to eq("codex")
    end

    it "refuses when the workspace was already cleaned up" do
      workflow.update_columns(cleaned_up_at: Time.current)
      post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("workspace_cleaned_up")
      expect(parse_body.dig("error", "message")).to eq("Workspace already cleaned up - use Start over.")
    end

    it "refuses when the workflow isn't failed" do
      workflow.update!(state: "running", finished_at: nil)
      post "/api/v1/admin/workflows/#{workflow.id}/retry_step", headers: auth
      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("workflow_not_failed")
    end
  end

  describe "POST /workflows/:id/cleanup_workspace" do
    it "stamps cleaned_up_at and returns the new value" do
      workflow.update!(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      workflow.steps.update_all(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      workflow.runs.update_all(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      expect(workflow.cleaned_up_at).to be_nil

      post "/api/v1/admin/workflows/#{workflow.id}/cleanup_workspace", headers: auth

      expect(response).to be_successful
      body = parse_body
      expect(body["ok"]).to be true
      expect(body["cleaned_up_at"]).to be_present
      expect(workflow.reload.cleaned_up_at).to be_present
    end

    it "refuses to clean up an active workflow workspace" do
      workflow.update!(state: "running", started_at: 1.minute.ago)
      step = workflow.steps.find_by!(kind: "implement")
      step.update!(state: "running", started_at: 1.minute.ago)
      step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        state: "running",
        started_at: 1.minute.ago,
        last_heartbeat_at: Time.current
      )

      post "/api/v1/admin/workflows/#{workflow.id}/cleanup_workspace", headers: auth

      expect(response).to have_http_status(:conflict)
      expect(parse_body.dig("error", "code")).to eq("workspace_active")
      expect(workflow.reload.cleaned_up_at).to be_nil
    end

    it "401s without a token" do
      post "/api/v1/admin/workflows/#{workflow.id}/cleanup_workspace"
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "GET /workflows/:id" do
    it "surfaces validation parity diagnostics (manifest, landing gate, main parity) without raw logs" do
      workflow.set_artifact!(LandingValidationManifest::ARTIFACT_KEY, "head_sha" => "abc", "targets" => [ { "name" => "rspec", "required" => true, "outcome" => "inconclusive", "reason" => "timed_out" } ])
      workflow.set_artifact!("landing_parity_gate", "ok" => false, "blockers" => [ { "code" => "required_result_inconclusive" } ])

      get "/api/v1/admin/workflows/#{workflow.id}", headers: auth

      body = response.parsed_body
      expect(body.dig("validation_parity", "landing_gate", "blockers", 0, "code")).to eq("required_result_inconclusive")
      expect(body.dig("validation_parity", "manifest", "targets", 0)).to include("name" => "rspec", "outcome" => "inconclusive")
    end

    it "returns the workflow's nested state without sibling workflows from the same Job" do
      original = workflow  # materialize before adding the sibling
      sibling = Workflow.create!(job: job, trigger_kind: "rebase", state: "succeeded",
                                  finished_at: Time.current)

      get "/api/v1/admin/workflows/#{original.id}", headers: auth
      expect(response).to be_successful

      body = parse_body
      expect(body).to include("id" => original.id, "trigger_kind" => "initial")
      expect(body["created_at"]).to be_present
      expect(body["updated_at"]).to be_present
      expect(body["steps"]).to be_an(Array)
      expect(body["steps"].size).to be > 0
      expect(body["steps"].first["created_at"]).to be_present
      expect(body["steps"].first["updated_at"]).to be_present
      # Sibling workflow on the same Job is NOT here — that's the
      # whole point of this endpoint vs /api/v1/admin/jobs/:id.
      expect(body).not_to have_key("workflows")
      expect(body["job"]).to include(
        "id"           => job.id,
        "repository"   => job.repository.slug,
        "issue_number" => job.issue_number
      )
    end

    it "exposes landing throughput metrics as a debug payload" do
      metrics = {
        "validation_decisions" => [
          {
            "context" => "auto_merge",
            "outcome" => "skipped",
            "match_type" => "exact_head",
            "reason" => "head/base/grader configuration match"
          }
        ]
      }
      workflow.set_artifact!(LandingThroughputMetrics::ARTIFACT_KEY, metrics)

      get "/api/v1/admin/workflows/#{workflow.id}", params: { verbose: 1 }, headers: auth

      expect(response).to be_successful
      expect(parse_body["landing_throughput_metrics"]).to eq(metrics)
    end

    it "404s for an unknown workflow id" do
      get "/api/v1/admin/workflows/999999", headers: auth
      expect(response).to have_http_status(:not_found)
    end

    it "401s without a token" do
      get "/api/v1/admin/workflows/#{workflow.id}"
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
