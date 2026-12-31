require "rails_helper"

RSpec.describe ProviderAvailabilityWakeup do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }

  before { clear_enqueued_jobs }
  after { clear_enqueued_jobs }

  it "wakes provider-paused workflows from WorkUnit blocked state without workflow artifacts" do
    job = Factories.job_record(user: user, repository: repository, state: "queued", agent_provider: "codex")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "codex")
    workflow.work_unit.block!(
      reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_until: 10.minutes.from_now,
      details: { "provider" => "codex" }
    )

    expect {
      described_class.call(provider: "codex", user: user)
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
  end

  it "wakes only workflows pinned to the recovered provider account" do
    user.update!(codex_auth_mode: "api_key", codex_api_key: "default-key")
    first = user.default_provider_account("codex")
    second = ProviderAccount.create!(
      user: user,
      provider_key: "codex",
      authentication_kind: "api_key",
      credential_payload: { "codex_auth_mode" => "api_key", "codex_api_key" => "second-key" },
      position: 1
    )
    build_blocked = lambda do |account, issue_number|
      job = Factories.job_record(
        user: user,
        repository: repository,
        issue_number: issue_number,
        state: "queued",
        agent_provider: "codex"
      )
      WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "codex").tap do |workflow|
        workflow.update!(provider_account: account)
        workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
      end
    end
    first_workflow = build_blocked.call(first, 71)
    second_workflow = build_blocked.call(second, 72)

    described_class.call(provider: "codex", user: user, provider_account: second)

    expect(WorkflowPhaseAdmissionJob).not_to have_been_enqueued.with(first_workflow.id)
    expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(second_workflow.id)
  end

  it "ignores replay workflows recorded only in legacy artifacts" do
    job = Factories.job_record(user: user, repository: repository, state: "queued", agent_provider: "codex")
    workflow = Workflow.create!(
      job: job,
      user: user,
      trigger_kind: "replay",
      state: "queued",
      agent_provider: "codex"
    )
    Step.create!(workflow: workflow, kind: "implement", position: 0)
    workflow.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON,
        "pause_reason" => StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON
      }
    )

    expect {
      described_class.call(provider: "codex", user: user)
    }.not_to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
  end

  it "ignores migrated artifact-only workflows that do not have a WorkUnit block" do
    job = Factories.job_record(user: user, repository: repository, state: "queued", agent_provider: "codex")
    workflow = Workflow.create!(
      job: job,
      user: user,
      trigger_kind: "initial",
      state: "queued",
      agent_provider: "codex",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON,
        "pause_reason" => StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON
      }
    )
    Step.create!(workflow: workflow, kind: "implement", position: 0)

    expect {
      described_class.call(provider: "codex", user: user)
    }.not_to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
  end

  it "forces an event wake for a routing hold past its scheduled timer dedupe" do
    job = Factories.job_record(user: user, repository: repository, state: "queued", agent_provider: "codex")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job, agent_provider: "codex")
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: repository.id, task_key: "initial", candidates: [],
      conditions: { usage: { provider: "codex", remaining_percent_less_than: 10 } },
      action: { type: "hold", resumption: { mode: "when_conditions_clear" } }
    )
    ProviderRoutingHold.create!(
      workflow: workflow,
      provider_routing_rule: rule,
      resumption_mode: "when_conditions_clear",
      reason: "Low usage",
      condition_evidence: { "matched" => true },
      matched_scope: { "source_scope" => "repository" },
      next_reevaluation_at: 5.minutes.from_now
    )
    WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, wait: 5.minutes)

    expect {
      described_class.call(provider: "codex", user: user)
    }.to have_enqueued_job(WorkflowPhaseAdmissionJob).with(workflow.id)
  end
end
