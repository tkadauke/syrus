require "rails_helper"

RSpec.describe JobExecutionOwnership, :ci_only do
  let_it_be(:creator) { Factories.user(agent_provider: "claude") }
  let_it_be(:claimant) { Factories.user(agent_provider: "codex") }
  let_it_be(:repository) { Factories.repository(user: creator) }
  let_it_be(:job) do
    Factories.job_record(
      user: creator,
      owner_user: creator,
      repository: repository,
      agent_provider: "claude",
      job_provider_setting: "default"
    )
  end
  let!(:creator_account) { provider_account(creator, "claude", "creator-claude") }
  let!(:claimant_codex_account) { provider_account(claimant, "codex", "claimant-codex") }

  def provider_account(user, provider, label)
    ProviderAccount.create!(
      user: user,
      provider_key: provider,
      authentication_kind: "api_key",
      credential_payload: provider == "claude" ? { "claude_oauth_token" => "token" } : { "codex_api_key" => "sk-test", "codex_auth_mode" => "api_key" },
      label: label,
      position: 0,
      enabled: true
    )
  end

  def blocked_workflow
    WorkUnits::Launcher.instantiate(kind: "initial", job: job).tap do |workflow|
      workflow.update!(agent_provider: "claude", provider_account: creator_account)
      workflow.work_unit.block!(reason: WorkUnits::Gates::ProviderAvailability::REASON)
    end
  end

  def start_run(workflow, user: creator, account: creator_account)
    workflow.runs.create!(
      job: job,
      step: workflow.steps.first,
      user: user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      provider_account: account,
      state: "running",
      started_at: Time.current
    )
  end

  def queue_run(workflow, user: creator, account: creator_account, model: nil, effort_level: nil)
    workflow.runs.create!(
      job: job,
      step: workflow.steps.first,
      user: user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      provider_account: account,
      model: model,
      effort_level: effort_level,
      state: "queued"
    )
  end

  before do
    RepositoryMembership.create!(repository: repository, user: claimant, role: "read")
    allow(AppEvents).to receive(:broadcast)
  end

  it "attributes newly instantiated work to the effective owner" do
    job.update!(owner_user: claimant, agent_provider: "codex")

    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)

    expect(workflow.user).to eq(claimant)
    expect(workflow.work_unit.work_intent.actor).to eq(claimant)
  end

  it "transfers a provider-blocked zero-Run workflow to the claimant and wakes admission" do
    workflow = blocked_workflow

    result = described_class.claim!(job: job, user: claimant)

    expect(result).to be_execution_rebound
    expect(job.reload).to have_attributes(owner_user: claimant, claimed_by_user: claimant, agent_provider: "codex")
    expect(workflow.reload).to have_attributes(
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account
    )
    expect(workflow.work_unit.work_intent.reload.actor).to eq(claimant)
    expect(workflow.runs.sole.user).to eq(claimant)
    expect(AppEvents).to have_received(:broadcast).with(
      user: claimant,
      type: "updated",
      resource: "workflow",
      id: workflow.id,
      changed: a_collection_including("execution_owner", "provider_admission")
    )
  end

  it "reactivates and transfers a blocked zero-Run workflow" do
    workflow = blocked_workflow
    workflow.update!(state: "blocked", finished_at: Time.current)

    result = described_class.claim!(job: job, user: claimant)

    expect(result).to be_execution_rebound
    expect(workflow.reload).to have_attributes(
      state: "queued",
      finished_at: nil,
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account
    )
    expect(workflow.runs.sole.user).to eq(claimant)
  end

  it "preserves an explicit provider while selecting the new owner's matching account" do
    claimant_claude_account = provider_account(claimant, "claude", "claimant-claude")
    job.update!(job_provider_setting: "claude")
    workflow = blocked_workflow

    described_class.claim!(job: job, user: claimant)

    expect(workflow.reload).to have_attributes(
      user: claimant,
      agent_provider: "claude",
      provider_account: claimant_claude_account
    )
  end

  it "keeps started workflow execution identity pinned while recording the social claim" do
    workflow = blocked_workflow
    step = workflow.steps.first
    Run.create!(
      job: job,
      step: step,
      user: creator,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      provider_account: creator_account,
      state: "running",
      started_at: Time.current
    )

    result = described_class.claim!(job: job, user: claimant)

    expect(result.execution_unchanged_reason).to eq("execution_already_started")
    expect(job.reload).to have_attributes(
      claimed_by_user: claimant,
      owner_user: creator,
      agent_provider: "claude"
    )
    expect(workflow.reload).to have_attributes(
      user: creator,
      agent_provider: "claude",
      provider_account: creator_account
    )
    expect(workflow.runs.sole).to have_attributes(user: creator, state: "running")
  end

  it "rebinds a running zero-Run workflow" do
    workflow = blocked_workflow
    workflow.update!(state: "running")

    result = described_class.claim!(job: job, user: claimant)

    expect(result).to be_execution_rebound
    expect(job.reload).to have_attributes(
      claimed_by_user: claimant,
      owner_user: claimant,
      agent_provider: "codex"
    )
    expect(workflow.reload).to have_attributes(
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account
    )
    expect(workflow.runs.sole.user).to eq(claimant)
  end

  it "rebinds an existing queued Run before it starts" do
    job.update!(model: "claude-sonnet", effort_level: "high")
    workflow = blocked_workflow
    workflow.update!(model: "claude-sonnet", effort_level: "high")
    run = queue_run(workflow, model: "claude-sonnet", effort_level: "high")

    result = described_class.claim!(job: job, user: claimant)

    expect(result).to be_execution_rebound
    expect(workflow.reload).to have_attributes(
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account,
      model: nil,
      effort_level: nil
    )
    expect(run.reload).to have_attributes(
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account,
      model: nil,
      effort_level: nil,
      started_at: nil
    )
    expect(job.reload).to have_attributes(agent_provider: "codex", model: nil, effort_level: nil)
  end

  # Regression: a claim taken mid-attempt was recorded and then never applied,
  # so every later attempt -- retries included -- still ran as the creator, on
  # the creator's provider account.
  describe "a claim taken while an attempt was running" do
    let!(:started) do
      blocked_workflow.tap do |workflow|
        workflow.update!(state: "running")
        start_run(workflow)
      end
    end

    before { described_class.claim!(job: job, user: claimant) }

    it "gives the next attempt to the claimant once the started one has ended" do
      started.update!(state: "failed")
      started.work_unit.mark_terminal!("failed")

      retry_workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)

      expect(job.reload).to have_attributes(owner_user: claimant, agent_provider: "codex")
      expect(retry_workflow).to have_attributes(user: claimant, provider_account: claimant_codex_account)
      expect(retry_workflow.work_unit.work_intent.actor).to eq(claimant)
      expect(started.reload.user).to eq(creator)
    end

    it "leaves ownership alone while the started attempt is still active" do
      result = described_class.apply_pending_claim!(job: job)

      expect(result.execution_unchanged_reason).to eq("execution_already_started")
      expect(job.reload.owner_user).to eq(creator)
    end
  end

  it "applies a pending claim to an attempt blocked before its first Run starts" do
    workflow = blocked_workflow
    job.update!(claimed_by_user: claimant, claimed_at: Time.current)

    result = described_class.apply_pending_claim!(job: job)

    expect(result).to be_execution_rebound
    expect(job.reload).to have_attributes(owner_user: claimant, agent_provider: "codex")
    expect(workflow.reload).to have_attributes(
      state: "queued",
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account
    )
    expect(workflow.runs.sole.user).to eq(claimant)
  end

  it "locks the workflow before deciding whether execution has started" do
    workflow = blocked_workflow
    # A worker starts the Run after selection but before the claimant
    # acquires the workflow lock. The claim must observe that Run.
    allow_any_instance_of(Workflow).to receive(:lock!).and_wrap_original do |lock, *args|
      start_run(workflow) if lock.receiver == workflow && workflow.runs.empty?
      lock.call(*args)
    end

    result = described_class.claim!(job: job, user: claimant)

    expect(result.execution_unchanged_reason).to eq("execution_already_started")
    expect(workflow.reload.user).to eq(creator)
    expect(workflow.runs.sole.user).to eq(creator)
    expect(job.reload).to have_attributes(owner_user: creator, claimed_by_user: claimant)
  end

  it "re-evaluates admission after explicitly assigning a zero-Run workflow owner" do
    workflow = blocked_workflow

    result = described_class.assign_owner!(job: job, user: claimant)

    expect(result).to be_execution_rebound
    expect(job.reload.owner_user).to eq(claimant)
    expect(job.claimed_by_user).to be_nil
    expect(workflow.reload.user).to eq(claimant)
    expect(workflow.runs.sole.user).to eq(claimant)
  end

  # Regression: explicit reassignment used to move the Job owner immediately
  # while leaving a started Workflow pinned to the previous owner. A later Run
  # then failed RunJob's execution-owner consistency check.
  it "defers explicit reassignment until the started attempt has ended" do
    previous_owner = Factories.user(agent_provider: "claude")
    previous_account = provider_account(previous_owner, "claude", "previous-owner-claude")
    RepositoryMembership.create!(repository: repository, user: previous_owner, role: "read")
    job.update!(owner_user: previous_owner)
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update!(state: "running", provider_account: previous_account)
    start_run(workflow, user: previous_owner, account: previous_account)

    result = described_class.assign_owner!(job: job, user: claimant)

    expect(result.execution_unchanged_reason).to eq("execution_already_started")
    expect(job.reload).to have_attributes(owner_user: previous_owner, claimed_by_user: claimant)
    expect(workflow.reload.user).to eq(previous_owner)

    workflow.update!(state: "failed")
    workflow.work_unit.mark_terminal!("failed")
    retry_workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)

    expect(job.reload.owner_user).to eq(claimant)
    expect(retry_workflow.user).to eq(claimant)
  end

  it "preserves a pending claimant when assigning the current owner again" do
    workflow = blocked_workflow
    workflow.update!(state: "running")
    start_run(workflow)
    described_class.claim!(job: job, user: claimant)

    result = described_class.assign_owner!(job: job, user: creator)

    expect(result.workflow).to be_nil
    expect(job.reload).to have_attributes(owner_user: creator, claimed_by_user: claimant)

    workflow.update!(state: "failed")
    workflow.work_unit.mark_terminal!("failed")
    retry_workflow = WorkUnits::Launcher.instantiate(kind: "retry", job: job)

    expect(retry_workflow.user).to eq(claimant)
  end

  it "releases a claim without reverting execution ownership or provider admission" do
    workflow = blocked_workflow
    described_class.claim!(job: job, user: claimant)

    admitted = workflow.runs.sole
    described_class.release_claim!(job: job)

    expect(job.reload).to have_attributes(owner_user: claimant, claimed_by_user: nil)
    expect(workflow.reload).to have_attributes(
      user: claimant,
      agent_provider: "codex",
      provider_account: claimant_codex_account
    )
    expect(workflow.runs.sole).to eq(admitted)
  end
end
