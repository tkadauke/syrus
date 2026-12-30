require "rails_helper"

RSpec.describe "In-place ladder retries" do
  let(:job) { Factories.job_record(agent_provider: "claude", state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude") }
  let(:step) { workflow.steps.create!(kind: "implement", state: "failed", position: 1) }
  let(:run) { step.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: "claude", app_revision: "abc1234") }

  def classify(code)
    run.create_run_diagnostic!(problem_code: code, problem_provenance: "structured", error_class: "Steps::Base::StepFailed")
    RunFailureClassifier.persist!(run)
  end

  def reconcile
    WorkEngine::Reconciler.call(source: "spec", run_id: run.id, execute_repairs: true).repair_plans
  end

  def route(held: false)
    candidates = %w[claude codex].map do |provider|
      ProviderRouting::Resolver::Candidate.new(provider:, model: "test-model", effort_level: nil)
    end
    allow(ProviderRouting::Resolver).to receive(:resolve).and_return(double(held?: held, panel?: false, candidates:))
    allow(AgentProviders.for("codex")).to receive(:configured_for_user?).and_return(true)
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
  end

  %w[provider_usage_limit rate_limited provider_transient agent_max_turns provider_prompt_too_long muse_rules_context_too_large].each do |code|
    it "switches in place for #{code} without resuming the old session" do
      classify(code)
      route
      if code == "provider_transient"
        AutoRetryAttempt.create!(job:, workflow:, run:, agent_provider: "claude", failure_classification: code,
          retry_kind: "fresh_session", attempt_number: 1, scheduled_at: Time.current, skipped_reason: "refused")
      end
      expect(reconcile.map(&:action)).to include("switch_provider")
      attempt = workflow.auto_retry_attempts.pending.sole
      expect(attempt).to have_attributes(retry_kind: "switch_provider_step", agent_provider: "codex")
      expect { AutoRetryJob.perform_now(attempt.id) }.to change { step.runs.count }.by(1)
      expect(step.reload.latest_run).to have_attributes(agent_provider: "codex", model: "test-model",
        parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
      expect(step.latest_run.artifacts.to_h).not_to have_key("operator_retry")
      expect(job.workflows.count).to eq(1)
      expect(WorkEngine::RelaunchCircuit.new(workflow, code)).to be_open
    end
  end

  it "tries the fresh-session rung before switching on a transient failure" do
    classify("provider_transient")
    route
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
    expect(reconcile.map(&:preconditions)).to include(hash_including("operation" => "retry_step"))
    expect(workflow.auto_retry_attempts.pending.sole).to have_attributes(retry_kind: "fresh_session", agent_provider: "claude")
  end

  let(:accounts) do
    [ 1, 2 ].map do |position|
      job.user.provider_accounts.create!(provider_key: "codex", position:, authentication_kind: "api_key",
        credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "test" })
    end
  end

  it "uses the routed account even when another account is the default" do
    classify("agent_max_turns")
    route
    candidate = ProviderRouting::Resolver::Candidate.new(provider: "codex", account_id: accounts.last.public_id,
      model: "routed-model", effort_level: nil)
    allow(AgentProviders.for("codex")).to receive(:configured_for_account?).and_return(true)
    allow(ProviderRouting::Resolver).to receive(:resolve).and_return(double(held?: false, panel?: false, candidates: [ candidate ]))
    reconcile
    AutoRetryJob.perform_now(workflow.auto_retry_attempts.pending.sole.id)
    expect(step.reload.latest_run).to have_attributes(provider_account: accounts.last, model: "routed-model")
  end

  it "reselects the first healthy routed account when the preferred account runs out of quota before dispatch" do
    classify("agent_max_turns")
    candidates = accounts.map do |account|
      ProviderRouting::Resolver::Candidate.new(provider: "codex", account_id: account.public_id,
        model: "model-#{account.position}", effort_level: nil)
    end
    allow(AgentProviders.for("codex")).to receive(:configured_for_account?).and_return(true)
    allow(ProviderRouting::Resolver).to receive(:resolve).and_return(double(held?: false, panel?: false, candidates:))
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    reconcile
    attempt = workflow.auto_retry_attempts.pending.sole
    expect(Repairs::AgentRetry.new(step).automatic_switch(run).account).to eq(accounts.first)

    allow(App::ProviderAvailability).to receive(:for_user).with(job.user, "codex", hash_including(provider_account: accounts.first))
      .and_return({ open: false, usage_exhausted: true })
    expect { AutoRetryJob.perform_now(attempt.id) }.to change { step.runs.count }.by(1)
    expect(step.reload.latest_run).to have_attributes(provider_account: accounts.last, model: candidates.last.model,
      agent_provider: "codex", parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "checks routing again under the retry lock" do
    classify("agent_max_turns")
    route
    reconcile
    attempt = workflow.auto_retry_attempts.pending.sole
    route(held: true)
    expect { AutoRetryJob.perform_now(attempt.id) }.not_to change(Run, :count)
    expect(attempt.reload.skipped_reason_code).to eq("repair_unavailable")
  end

  it "does not switch to an unavailable provider or increase the turn budget" do
    classify("agent_max_turns")
    route
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: true })
    expect(reconcile.map(&:preconditions)).to include(hash_including("operator_rung" => "retry_step"))
    expect(workflow.auto_retry_attempts).to be_empty
  end

  it "holds a typed defect without charging, then retries exactly once across deployments" do
    CaptureRunDiagnostic.capture(run, NoMethodError.new("failure"))
    expect(RunFailureClassifier.persist!(run.reload).classification).to eq("syrus_defect")
    [ nil, "dev", run.app_revision ].each do |revision|
      allow(SyrusVersion).to receive(:current).and_return(revision)
      expect(reconcile.map(&:action)).to include("wait_for_repair")
      expect(workflow.auto_retry_attempts).to be_empty
    end
    allow(SyrusVersion).to receive(:current).and_return("def5678")
    expect(reconcile.map(&:preconditions)).to include(hash_including("operation" => "deploy_fix"))
    attempt = workflow.auto_retry_attempts.sole
    expect(attempt.retry_kind).to eq("deploy_fix")
    expect { AutoRetryJob.perform_now(attempt.id) }.to change { step.runs.count }.by(1)
    next_run = step.reload.latest_run
    next_run.update_columns(state: "failed", app_revision: "def5678")
    step.update_columns(state: "failed")
    workflow.reload.update_columns(state: "failed")
    next_run.create_run_diagnostic!(problem_code: "syrus_defect", problem_provenance: "structured", error_class: "KeyError")
    allow(SyrusVersion).to receive(:current).and_return("aaa1234")
    plans = WorkEngine::Reconciler.call(source: "spec", run_id: next_run.id, execute_repairs: true).repair_plans
    expect(plans.map(&:preconditions)).to include(hash_including("operator_rung" => "break_glass"))
    expect(workflow.auto_retry_attempts.count).to eq(1)
  end

  it "keeps ordinary queue relaunches behind the same deployment gate" do
    classify("syrus_defect")
    allow(SyrusVersion).to receive(:current).and_return(run.app_revision)
    expect(WorkEngine::RelaunchCircuit.open?(job, definition: "initial")).to be(true)
    allow(SyrusVersion).to receive(:current).and_return("def5678")
    expect(WorkEngine::RelaunchCircuit.open?(job, definition: "initial")).to be(false)
    run.update_columns(app_revision: nil)
    expect(WorkEngine::RelaunchCircuit.open?(job, definition: "initial")).to be(true)
  end

  it "refuses a queued retry after rollback to the failed revision" do
    classify("syrus_defect")
    allow(SyrusVersion).to receive(:current).and_return("def5678")
    reconcile
    attempt = workflow.auto_retry_attempts.sole
    allow(SyrusVersion).to receive(:current).and_return(run.app_revision)
    expect { AutoRetryJob.perform_now(attempt.id) }.not_to change(Run, :count)
  end

  it "keeps an unknown application error operator-only even after a deployment" do
    allow(SyrusVersion).to receive(:current).and_return("def5678")
    CaptureRunDiagnostic.capture(run, RuntimeError.new("NoMethodError"))
    expect(reconcile.map(&:action)).not_to include("retry_failed_step")
    expect(workflow.auto_retry_attempts).to be_empty
  end
end
