require "rails_helper"

RSpec.describe Repairs::AgentRetry do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:, state: "failed") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago) }
  let(:step) { workflow.steps.create!(kind: "implement", state: "failed", position: 1, details: { "failure_code" => code }) }
  let(:code) { "agent_max_turns" }
  let!(:run) { step.runs.create!(job:, trigger_kind: "initial", agent_provider: "claude", state: "failed", agent_turns: 40) }

  before do
    %w[claude codex].each do |provider|
      allow(AgentProviders.for(provider)).to receive(:configured_for_user?).and_return(true)
      allow(AgentProviders.for(provider)).to receive(:configured_for_account?).and_return(true)
    end
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
  end

  def mode(operation, actor: user)
    choice = Repairs::Availability.new(job).offered_choices.find { |option| option.operation == operation }
    RetryJobs::Modes::AgentRetry.new(job:, actor:, source_workflow_id: workflow.id, choice: choice&.identity)
  end

  it "requires an authorized operator at execution" do
    expect(mode("increase_budget", actor: nil).execute).not_to be_success
    expect(mode("increase_budget", actor: Factories.user).execute).not_to be_success
    expect(workflow.reload).to be_failed
  end

  it "increases only this retry's budget and refuses replay" do
    retry_mode = mode("increase_budget")
    expect(retry_mode.preflight).to be_eligible
    result = retry_mode.execute
    expect(result.run.artifacts.dig("operator_retry", "max_turns")).to eq(80)
    expect(result.run.agent_provider).to eq("claude")
    expect { expect(retry_mode.preflight).not_to be_eligible }.not_to change(Run, :count)
  end

  it "does not offer a budget beyond the user setting range or to unrelated failures" do
    run.update!(agent_turns: 1000)
    expect(mode("increase_budget").preflight).not_to be_eligible
    step.update!(details: { "failure_code" => "provider_transient" })
    expect(Repairs::Availability.new(job).offered_choices).to be_empty
  end

  it "rechecks the alternate route and starts a fresh session with its model" do
    candidate = ProviderRouting::Resolver::Candidate.new(provider: "codex", model: "test-model", effort_level: nil)
    resolution = double(held?: false, panel?: false, candidates: [ candidate ])
    allow(ProviderRouting::Resolver).to receive(:resolve).and_return(resolution)
    retry_mode = mode("switch_provider")
    expect(retry_mode.preflight).to be_eligible
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: true })
    expect(retry_mode.execute).not_to be_success
    allow(App::ProviderAvailability).to receive(:for_user).and_return({ open: false })
    expect(retry_mode.execute.run).to have_attributes(agent_provider: "codex", model: "test-model",
      parent_session_id: Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "prefers the latest Run diagnostic over a stale step failure code" do
    run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", problem_code: "provider_transient")
    expect(mode("increase_budget").preflight).not_to be_eligible
  end

  it "withdraws retries on a routing hold, missing credentials or a changed source Run" do
    choice = mode("increase_budget")
    expect(choice.preflight).to be_eligible
    allow(ProviderRouting::Resolver).to receive(:resolve).and_return(double(held?: true))
    expect(choice.execute).not_to be_success
    allow(ProviderRouting::Resolver).to receive(:resolve).and_call_original
    adapter = AgentProviders.for(run.agent_provider)
    allow(adapter).to receive(:configured_for_user?).and_return(false)
    allow(adapter).to receive(:configured_for_account?).and_return(false)
    expect(choice.execute).not_to be_success
    allow(adapter).to receive(:configured_for_user?).and_return(true)
    allow(adapter).to receive(:configured_for_account?).and_return(true)
    step.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_turns: 40)
    expect(choice.execute).not_to be_success
    expect(workflow.reload).to be_failed
  end

  context "after authentication failure" do
    let(:code) { "provider_auth_expired" }

    it "finishes quietly when another probe reopens the workflow during the external call" do
      retry_mode = mode("recheck_external")
      first = retry_mode.enqueue_probe(actor: user, origin: "job_page")
      passed = ProviderProbes::ResultMapper::Result.new("passed", nil, {})
      replacement = nil
      allow(AgentProviders.for("claude")).to receive(:probe) do
        unless replacement
          replacement = retry_mode.enqueue_probe(actor: user, origin: "job_page")
          RecheckAgentJob.perform_now(replacement.id, user.id, "job_page")
        end
        passed
      end

      RecheckAgentJob.perform_now(first.id, user.id, "job_page")
      expect(first.reload.result_code).to eq("passed")
      expect(workflow.reload).to be_running
      expect(step.runs.count).to eq(2)
      expect(job.recovery_interventions.count).to eq(1)
      expect { expect(retry_mode.enqueue_probe(actor: user, origin: "job_page")).to be_nil }
        .not_to change(ProviderProbe, :count)
    end

    it "uses the locked Run when a repeatable-read snapshot still points at an older probe" do
      retry_mode = mode("recheck_external")
      first = retry_mode.enqueue_probe(actor: user, origin: "job_page")
      first.update!(state: "completed", result_code: "passed")
      # SQLite cannot retain a MySQL pre-lock snapshot. Give the executor
      # the exact choices a plain read in that snapshot would have returned.
      stale = Repairs::Availability.new(job).offered_choices
      replacement = retry_mode.enqueue_probe(actor: user, origin: "job_page")
      expect(stale.first.source.artifacts["retry_probe_id"]).to eq(first.id)
      allow_any_instance_of(Repairs::Availability).to receive(:offered_choices).and_return(stale)

      expect(retry_mode.execute(probe: first)).not_to be_success
      expect(run.reload.artifacts["retry_probe_id"]).to eq(replacement.id)
      expect(workflow.reload).to be_failed
      expect(step.runs.count).to eq(1)
    end

    it "ignores a late pass from a superseded probe and admits only the current one" do
      retry_mode = mode("recheck_external")
      first, latest = Array.new(2) { retry_mode.enqueue_probe(actor: user, origin: "job_page") }
      allow(AgentProviders.for("claude")).to receive(:probe).and_return(ProviderProbes::ResultMapper::Result.new("passed", nil, {}))
      RecheckAgentJob.perform_now(first.id, user.id, "job_page")
      expect(first.reload.result_code).to eq("passed")
      expect(step.runs.count).to eq(1)
      RecheckAgentJob.perform_now(latest.id, user.id, "job_page")
      expect(step.runs.count).to eq(2)
      expect(retry_mode.execute(probe: latest.reload)).not_to be_success
      expect(step.runs.count).to eq(2)
    end

    it "does not retry on failed probes and retries once on a matching pass" do
      retry_mode = mode("recheck_external")
      expect(retry_mode.preflight).to be_eligible
      expect(retry_mode.execute).not_to be_success
      %w[provider_error passed].each do |code|
        probe = retry_mode.enqueue_probe(actor: user, origin: "job_page")
        result = ProviderProbes::ResultMapper::Result.new(code, nil, {})
        allow(AgentProviders.for("claude")).to receive(:probe).and_return(result)
        2.times { RecheckAgentJob.perform_now(probe.id, user.id, "job_page") }
        expect(probe.reload.result_code).to eq(code)
        expect(step.runs.count).to eq(code == "passed" ? 2 : 1)
      end
    end
  end
end
