require "rails_helper"

RSpec.describe WorkUnits::Launcher do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository) }

  def loaded_config(yaml)
    RepoDefaultBranchSyrusYml::Result.new(
      config: SyrusYml.new(yaml).parse,
      source: ".syrus.yml",
      note: nil,
      outcome: :loaded
    )
  end

  before { clear_enqueued_jobs }
  after { clear_enqueued_jobs }

  it "instantiates the workflow template declared by the work definition" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)

    expect(workflow).to be_persisted
    expect(workflow).to have_attributes(job: job, trigger_kind: "manual_visual_review")
    expect(workflow.steps.pluck(:kind)).to eq(%w[prepare visual_review])
  end

  it "restores a deleted branch before materializing workflow ownership" do
    observed_workflow_counts = []
    allow(BranchCleanup::DeletionFence).to receive(:ensure_present!) do |job:|
      observed_workflow_counts << job.workflows.count
      :restored
    end

    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)

    expect(observed_workflow_counts).to eq([ 0 ])
    expect(workflow).to be_persisted
  end

  it "creates a shadow work intent and unit for the workflow attempt" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)
    unit = workflow.work_unit
    intent = unit.work_intent

    expect(intent).to have_attributes(
      kind: "manual_visual_review",
      state: "requested",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      priority: job.priority,
      actor: user,
      source_type: "workflow_launch"
    )
    expect(unit).to have_attributes(
      kind: "manual_visual_review",
      state: "queued",
      repository: repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    expect(unit.work_unit_members.map { |member| [ member.job_id, member.role ] }).to eq([[ job.id, "primary" ]])
    expect(unit.work_unit_locks.pluck(:lock_key)).to contain_exactly("job:#{job.id}")
  end

  it "creates shadow ownership for normal initial jobs" do
    workflow = described_class.instantiate(kind: "initial", job: job)

    expect(workflow.work_unit).to have_attributes(kind: "initial", scope_type: "job", scope_id: job.id)
    expect(workflow.work_unit.work_intent).to have_attributes(kind: "initial", scope_type: "job", scope_id: job.id)
  end

  it "snapshots planned execution requirements from the job onto the initial workflow" do
    job.update!(
      planned_execution_project_label: "iOS",
      planned_execution_target_label: "//ios:app",
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "inferred"
    )

    workflow = described_class.instantiate(kind: "initial", job: job)

    expect(workflow.planned_execution_json).to eq(
      "project_label" => "iOS",
      "target_label" => "//ios:app",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "inferred"
    )
  end

  it "infers and persists planned execution requirements before instantiating the workflow" do
    allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_call_original
    allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(job).and_return(
      loaded_config(<<~YAML)
        project:
          label: macOS Client
          capabilities:
            os: macos
      YAML
    )

    workflow = described_class.instantiate(kind: "initial", job: job)

    expected = {
      "project_label" => "macOS Client",
      "target_label" => "//:repo",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "inferred"
    }
    expect(job.reload.planned_execution_json).to eq(expected)
    expect(workflow.planned_execution_json).to eq(expected)
  end

  it "copies the job plan when a workflow template is instantiated directly" do
    job.update!(
      planned_execution_project_label: "macOS Desktop",
      planned_execution_target_label: "//desktop:app",
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "explicit"
    )
    allow(RepoDefaultBranchSyrusYml).to receive(:for_job).and_call_original
    allow(RepoDefaultBranchSyrusYml).to receive(:for_job).with(job).and_return(
      RepoDefaultBranchSyrusYml::Result.new(config: nil, source: "none", note: "stubbed", outcome: :absent)
    )

    workflow = Workflows::Initial.instantiate(job: job)

    expect(workflow.planned_execution_json).to eq(job.planned_execution_json)
  end

  it "preserves planned execution requirements for follow-up workflows" do
    job.update!(
      planned_execution_project_label: "macOS",
      planned_execution_target_label: "//desktop:grade/macos",
      planned_execution_capabilities: { "os" => [ "macos" ] },
      planned_execution_source: "explicit"
    )

    chat_feedback = described_class.instantiate(kind: "chat_feedback", job: job, artifacts: { "chat_feedback" => "Please adjust." })
    chat_feedback.work_unit.mark_terminal!("cancelled")
    retry_workflow = described_class.instantiate(kind: "retry", job: job)
    retry_workflow.work_unit.mark_terminal!("cancelled")
    rebase = described_class.instantiate(kind: "rebase", job: job, base_branch: "main")

    [ chat_feedback, retry_workflow, rebase ].each do |workflow|
      expect(workflow.planned_execution_json).to eq(job.planned_execution_json)
    end
  end

  it "allows an explicit workflow launch override without changing the job plan" do
    job.update!(
      planned_execution_capabilities: { "os" => [ "linux" ] },
      planned_execution_source: "defaulted"
    )

    workflow = described_class.instantiate(
      kind: "manual_agentic_run",
      job: job,
      artifacts: { "manual_agentic_run_instructions" => "Check Windows packaging." },
      planned_execution_requirements: {
        project_label: "macOS",
        target_label: "//desktop:package",
        capabilities: { "os" => [ "macos" ] },
        source: "explicit"
      }
    )

    expect(workflow.planned_execution_json).to eq(
      "project_label" => "macOS",
      "target_label" => "//desktop:package",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "explicit"
    )
    expect(job.reload.planned_execution_json).to eq(
      "project_label" => nil,
      "target_label" => nil,
      "capabilities" => { "os" => [ "linux" ] },
      "source" => "defaulted"
    )
  end

  it "refreshes default-backed workflow providers before WorkUnit gates run" do
    user.update!(agent_provider: "claude", codex_api_key: "ck-test")
    job.update!(agent_provider: "claude", job_provider_setting: "default")
    workflow = described_class.instantiate(kind: "initial", job: job)
    user.update!(agent_provider: "codex")

    allow(WorkUnits::Scheduler).to receive(:evaluate!) do |unit, **|
      expect(unit.workflow.agent_provider).to eq("codex")
      WorkUnits::GateResult.pass
    end
    result = described_class.start!(workflow)

    expect(result).to be_started
    expect(result.run.step).to eq(workflow.first_step)
    expect(workflow.reload.agent_provider).to eq("codex")
  end

  it "does not route the provider or evaluate gates for a workflow that already started" do
    workflow = described_class.instantiate(kind: "initial", job: job)
    workflow.first_step.runs.create!(job: job, user: job.user, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
    allow(StepDispatcher).to receive(:refresh_default_workflow_agent_provider!)
    allow(WorkUnits::Scheduler).to receive(:evaluate!)
    allow(StepDispatcher).to receive(:start_workflow)

    result = described_class.start!(workflow)

    expect(result.status).to eq("not_started")
    expect(StepDispatcher).not_to have_received(:refresh_default_workflow_agent_provider!)
    expect(WorkUnits::Scheduler).not_to have_received(:evaluate!)
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "does not route the provider again for a workflow still waiting its recorded Epic sibling turn" do
    workflow = described_class.instantiate(kind: "initial", job: job)
    allow(StepDispatcher).to receive(:sibling_turn_wait_recorded?).and_call_original
    allow(StepDispatcher).to receive(:sibling_turn_wait_recorded?).with(workflow).and_return(true)
    allow(StepDispatcher).to receive(:refresh_default_workflow_agent_provider!)
    allow(StepDispatcher).to receive(:start_workflow)

    expect(described_class.start!(workflow).status).to eq("not_started")
    expect(StepDispatcher).not_to have_received(:refresh_default_workflow_agent_provider!)
    expect(StepDispatcher).not_to have_received(:start_workflow)
  end

  it "does not start workflow runs for backlogged jobs" do
    backlogged = Factories.job_record(user: user, repository: repository, state: "backlog")
    workflow = described_class.instantiate(kind: "initial", job: backlogged)

    result = described_class.start!(workflow)

    expect(result).to have_attributes(status: "not_started", run: nil)
    expect(workflow.first_step.runs).to be_empty
    expect(WorkUnits::StartBlock.for(workflow.reload)).to be_blocked_for(StepDispatcher::BACKLOG_BLOCK_REASON)
  end

  it "rejects a repeated non-idempotent launch of the same kind while the first is still active" do
    first = described_class.instantiate(kind: "manual_visual_review", job: job)

    expect {
      described_class.instantiate(kind: "manual_visual_review", job: job)
    }.to raise_error(WorkUnits::Launcher::LockConflict) { |error| expect(error.lock_key).to eq("job:#{job.id}:manual_visual_review") }

    expect(WorkUnit.where(kind: "manual_visual_review", scope_type: "job", scope_id: job.id).count).to eq(1)
    expect(first.work_unit).to be_active
  end

  # WorkUnits::Launcher#create_lock! used to only raise
  # LockConflict for landing kinds; every other kind silently swallowed a
  # conflict and let a second WorkUnit + Workflow + Step chain materialize
  # anyway, which would go on to actually run once the first unit's lock
  # released. These specs pin the fix for the kinds called out in the bug
  # report: two concurrent triggers for the same Job/kind must produce
  # exactly one Workflow, whether the conflict is same-kind (the DB-level
  # active_dedup_key backstop) or cross-kind sharing the same "job:<id>"
  # lock (the app-level create_lock! check).
  describe "duplicate follow-up workflow prevention" do
    it "produces exactly one chat_feedback Workflow for two concurrent triggers" do
      described_class.instantiate(kind: "chat_feedback", job: job)

      expect {
        expect { described_class.instantiate(kind: "chat_feedback", job: job) }
          .to raise_error(WorkUnits::Launcher::LockConflict)
      }.not_to change { job.workflows.where(trigger_kind: "chat_feedback").count }

      expect(job.workflows.where(trigger_kind: "chat_feedback").count).to eq(1)
    end

    it "produces exactly one pr_comment Workflow for two concurrent triggers" do
      described_class.instantiate(kind: "pr_comment", job: job)

      expect {
        expect { described_class.instantiate(kind: "pr_comment", job: job) }
          .to raise_error(WorkUnits::Launcher::LockConflict)
      }.not_to change { job.workflows.where(trigger_kind: "pr_comment").count }

      expect(job.workflows.where(trigger_kind: "pr_comment").count).to eq(1)
    end

    it "produces exactly one ci_failure Workflow for two concurrent triggers" do
      described_class.instantiate(kind: "ci_failure", job: job)

      expect {
        expect { described_class.instantiate(kind: "ci_failure", job: job) }
          .to raise_error(WorkUnits::Launcher::LockConflict)
      }.not_to change { job.workflows.where(trigger_kind: "ci_failure").count }

      expect(job.workflows.where(trigger_kind: "ci_failure").count).to eq(1)
    end

    it "produces exactly one rebase Workflow for two concurrent triggers" do
      described_class.instantiate(kind: "rebase", job: job, base_branch: "main")

      expect {
        expect { described_class.instantiate(kind: "rebase", job: job, base_branch: "main") }
          .to raise_error(WorkUnits::Launcher::LockConflict)
      }.not_to change { job.workflows.where(trigger_kind: "rebase").count }

      expect(job.workflows.where(trigger_kind: "rebase").count).to eq(1)
    end

    it "produces exactly one retry Workflow for two concurrent triggers" do
      described_class.instantiate(kind: "retry", job: job)

      expect {
        expect { described_class.instantiate(kind: "retry", job: job) }
          .to raise_error(WorkUnits::Launcher::LockConflict)
      }.not_to change { job.workflows.where(trigger_kind: "retry").count }

      expect(job.workflows.where(trigger_kind: "retry").count).to eq(1)
    end

    it "retains pr_comment work behind a cross-kind conflict sharing the same job lock" do
      described_class.instantiate(kind: "chat_feedback", job: job)
      expect {
        waiting = described_class.instantiate(kind: "pr_comment", job: job)
        expect(waiting.steps).not_to be_empty
        expect(waiting.work_unit.work_unit_locks).to be_empty
      }.to change { job.workflows.where(trigger_kind: "pr_comment").count }.by(1)
    end

    it "materializes pr_comment work before it waits behind an active lock" do
      described_class.instantiate(kind: "chat_feedback", job: job)

      waiting = described_class.instantiate(kind: "pr_comment", job: job)

      expect(waiting.reload.trigger_kind).to eq("pr_comment")
      expect(waiting.steps.pluck(:kind)).to include("respond")
      expect(waiting.work_unit.work_unit_locks).to be_empty
    end

    it "still materializes definitions that wait behind an active lock" do
      owner = described_class.instantiate(kind: "pr_comment", job: job)

      waiting = described_class.instantiate(kind: "chat_feedback", job: job)

      expect(owner.work_unit.work_unit_locks.pluck(:lock_key)).to include("job:#{job.id}")
      expect(waiting).to be_persisted
      expect(waiting.steps).to be_present
      expect(waiting.work_unit.work_unit_locks).to be_empty
    end

    it "still materializes definitions that do not enforce lock conflicts" do
      owner = described_class.instantiate(kind: "initial", job: job)
      allow_any_instance_of(WorkDefinitions::PrComment).to receive(:lock_conflicts_enforced?).and_return(false)

      non_enforcing = described_class.instantiate(kind: "pr_comment", job: job)

      expect(owner.work_unit.work_unit_locks.pluck(:lock_key)).to include("job:#{job.id}")
      expect(non_enforcing).to be_persisted
      expect(non_enforcing.steps).to be_present
      expect(non_enforcing.work_unit.work_unit_locks).to be_empty
    end

    it "treats MySQL duplicate active_dedup_key errors as lock conflicts" do
      owner = described_class.instantiate(kind: "initial", job: job)
      error = ActiveRecord::RecordNotUnique.new(
        "Mysql2::Error: Duplicate entry 'job:#{job.id}:initial' for key 'work_units.idx_work_units_active_dedup_key_unique'"
      )
      allow(WorkUnit).to receive(:create!).and_raise(error)

      expect {
        described_class.instantiate(kind: "initial", job: job)
      }.to raise_error(WorkUnits::Launcher::LockConflict) { |error| expect(error.lock_key).to eq("job:#{job.id}:initial") }

      expect(WorkUnit.where(kind: "initial", scope_type: "job", scope_id: job.id)).to contain_exactly(owner.work_unit)
    end

    # Regression: a second Epic release pass launched the initial workflow of
    # each already-released child again. The launch hit the active-dedup
    # conflict and Job#create_initial_run_unless_started rescued it inside the
    # release transaction, but the WorkIntent created first survived as a
    # requested intent with no unit. JobWakeup later started it, and every
    # child of the Epic was implemented a second time.
    it "leaves no requested WorkIntent behind when a conflict is rescued inside an enclosing transaction" do
      owner = described_class.instantiate(kind: "initial", job: job)

      ActiveRecord::Base.transaction do
        described_class.instantiate(kind: "initial", job: job)
      rescue WorkUnits::Launcher::LockConflict
        nil
      end

      expect(WorkIntent.where(kind: "initial", scope_type: "job", scope_id: job.id))
        .to contain_exactly(owner.work_unit.work_intent)
    end

    it "leaves no requested WorkIntent behind when a lock-key conflict is rescued inside an enclosing transaction" do
      described_class.instantiate(kind: "chat_feedback", job: job)
      intent_count = WorkIntent.count

      ActiveRecord::Base.transaction do
        described_class.instantiate(kind: "chat_feedback", job: job)
      rescue WorkUnits::Launcher::LockConflict
        nil
      end

      expect(WorkIntent.count).to eq(intent_count)
    end

    it "does not read the violated index from the message: an unrelated violation naming the dedup index re-raises when no unit owns the key" do
      error = ActiveRecord::RecordNotUnique.new("Duplicate entry for key 'idx_work_units_active_dedup_key_unique'")
      allow(WorkUnit).to receive(:create!).and_raise(error)
      stub_const("#{described_class}::ACTIVE_DEDUP_OWNER_LOOKUP_DELAY", 0)

      expect {
        described_class.instantiate(kind: "initial", job: job)
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "treats a violation with a different message as the dedup race when an active unit owns the key" do
      owner = described_class.instantiate(kind: "initial", job: job)
      allow(WorkUnit).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique.new("UNIQUE constraint failed: something else"))

      expect {
        described_class.instantiate(kind: "initial", job: job)
      }.to raise_error(WorkUnits::Launcher::LockConflict) { |e| expect(e.work_unit).to eq(owner.work_unit) }
    end

    it "treats a duplicate active_dedup_key error as a lock conflict once the owner becomes visible" do
      owner = described_class.instantiate(kind: "initial", job: job)
      allow(WorkUnit).to receive(:create!).and_raise(ActiveRecord::RecordNotUnique.new("Duplicate entry"))
      lookups = 0
      allow(WorkUnits::Ownership).to receive(:active_unit_for_dedup_key).and_call_original
      allow(WorkUnits::Ownership).to receive(:active_unit_for_dedup_key).with("job:#{job.id}:initial") do
        lookups += 1
        lookups == 1 ? nil : owner.work_unit
      end
      stub_const("#{described_class}::ACTIVE_DEDUP_OWNER_LOOKUP_DELAY", 0)

      expect {
        described_class.instantiate(kind: "initial", job: job)
      }.to raise_error(WorkUnits::Launcher::LockConflict) { |error| expect(error.lock_key).to eq("job:#{job.id}:initial") }
    end
  end

  it "blocks feedback workflows for sibling jobs in the same epic" do
    epic = Factories.epic(user: user, repository: repository)
    first_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 101)
    second_job = Factories.job_record(user: user, repository: repository, epic: epic, issue_number: 102)
    first = described_class.instantiate(kind: "pr_comment", job: first_job)

    second = described_class.instantiate(kind: "chat_feedback", job: second_job)
    result = described_class.start!(second)

    expect(first.work_unit.work_unit_locks.pluck(:lock_key)).to include("epic_feedback:#{epic.id}")
    expect(second.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly("job:#{second_job.id}")
    expect(result).to be_blocked
    expect(result.reason).to eq("active_work_lock")
    expect(result.work_unit.blocked_details).to include(
      "lock_key" => "epic_feedback:#{epic.id}",
      "work_unit_id" => first.work_unit.id
    )
  end

  it "allows feedback workflows for jobs in different epics to own different feedback locks" do
    first_epic = Factories.epic(user: user, repository: repository)
    second_epic = Factories.epic(user: user, repository: repository)
    first_job = Factories.job_record(user: user, repository: repository, epic: first_epic, issue_number: 101)
    second_job = Factories.job_record(user: user, repository: repository, epic: second_epic, issue_number: 102)

    first = described_class.instantiate(kind: "pr_comment", job: first_job)
    second = described_class.instantiate(kind: "chat_feedback", job: second_job)

    expect(first.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly("job:#{first_job.id}", "epic_feedback:#{first_epic.id}")
    expect(second.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly("job:#{second_job.id}", "epic_feedback:#{second_epic.id}")
  end

  it "creates a fresh intent and unit for repeated non-idempotent launches after the first unit is terminal" do
    first = described_class.instantiate(kind: "manual_visual_review", job: job)
    first.work_unit.mark_terminal!("cancelled")

    second = described_class.instantiate(kind: "manual_visual_review", job: job)

    expect(second).not_to eq(first)
    expect(second.work_unit).not_to eq(first.work_unit)
    expect(second.work_unit.work_intent).not_to eq(first.work_unit.work_intent)
  end

  it "reuses the active workflow for an idempotent launch" do
    first = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: "manual-visual-review:#{job.id}")
    second = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: "manual-visual-review:#{job.id}")

    expect(second).to eq(first)
    expect(WorkIntent.where(idempotency_key: "manual-visual-review:#{job.id}").count).to eq(1)
    expect(first.work_unit.work_intent.work_units.count).to eq(1)
  end

  it "creates a new unit for the same idempotent intent after the prior unit is terminal" do
    first = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: "manual-visual-review:#{job.id}")
    first.work_unit.mark_terminal!("failed")

    second = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: "manual-visual-review:#{job.id}")

    expect(second).not_to eq(first)
    expect(second.work_unit.work_intent).to eq(first.work_unit.work_intent)
    expect(second.work_unit).not_to eq(first.work_unit)
  end

  it "only reuses a succeeded workflow when completion-aware deduplication is requested" do
    key = "manual-visual-review:#{job.id}"
    first = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: key)
    first.update_columns(state: "succeeded", finished_at: Time.current)
    first.work_unit.mark_terminal!("succeeded")

    completed = described_class.instantiate(
      kind: "manual_visual_review",
      job: job,
      idempotency_key: key,
      completion_aware: true
    )
    retry_workflow = described_class.instantiate(kind: "manual_visual_review", job: job, idempotency_key: key)

    expect(completed).to eq(first)
    expect(retry_workflow).not_to eq(first)
    expect(first.work_unit.work_intent.work_units.count).to eq(2)
  end

  it "passes artifacts and agent provider through to the workflow template" do
    workflow = described_class.instantiate(
      kind: "ci_failure",
      job: job,
      artifacts: { "head_sha" => "abc123" },
      agent_provider: "codex"
    )

    expect(workflow.trigger_kind).to eq("ci_failure")
    expect(workflow.agent_provider).to eq("codex")
    expect(workflow.artifact("head_sha")).to eq("abc123")
  end

  it "snapshots launch artifacts on the work intent for later relaunches" do
    workflow = described_class.instantiate(
      kind: "ci_failure",
      job: job,
      artifacts: { "head_sha" => "abc123", "base_sha" => "base456" }
    )

    expect(workflow.work_unit.work_intent.payload_artifacts).to include(
      "head_sha" => "abc123",
      "base_sha" => "base456"
    )
  end

  it "uses work intent payload artifacts when relaunching an intent" do
    workflow = described_class.instantiate(
      kind: "ci_failure",
      job: job,
      artifacts: { "head_sha" => "abc123", "base_sha" => "base456" },
      idempotency_key: "ci-failure:#{job.id}:abc123"
    )
    intent = workflow.work_unit.work_intent
    workflow.work_unit.mark_terminal!("failed")

    relaunched = described_class.instantiate_intent!(intent)

    expect(relaunched).not_to eq(workflow)
    expect(relaunched.artifact("head_sha")).to eq("abc123")
    expect(relaunched.artifact("base_sha")).to eq("base456")
  end

  it "passes workflow-specific options through to specialized templates" do
    workflow = described_class.instantiate(
      kind: "rebase",
      job: job,
      base_branch: "syrus/parent"
    )

    expect(workflow.trigger_kind).to eq("rebase")
    expect(workflow.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq("syrus/parent")
  end

  it "uses maintenance-scoped locks for rebase workflows so they can recover active job work" do
    active = described_class.instantiate(kind: "initial", job: job)

    rebase = described_class.instantiate(kind: "rebase", job: job, base_branch: "main")

    expect(active.work_unit.work_unit_locks.pluck(:lock_key)).to include("job:#{job.id}")
    expect(rebase.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly("maintenance:rebase:job:#{job.id}")
  end

  it "does not take the broad repository lock for main repair when the repair-blocking policy is disabled" do
    repository.update!(main_branch_repair_blocks_work: false)
    repair_job = Factories.job_record(user: user, repository: repository)

    workflow = described_class.instantiate(kind: "main_branch_repair", job: repair_job)

    expect(workflow.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly(
      "job:#{repair_job.id}",
      "main_branch_repair:repository:#{repository.id}"
    )
  end

  it "keeps the broad repository lock for main repair when the repair-blocking policy is enabled" do
    repository.update!(main_branch_repair_blocks_work: true)
    repair_job = Factories.job_record(user: user, repository: repository)

    workflow = described_class.instantiate(kind: "main_branch_repair", job: repair_job)

    expect(workflow.work_unit.work_unit_locks.pluck(:lock_key)).to include("repository:#{repository.id}")
  end

  it "allows landing work past legacy main-repair repository locks when the repair-blocking policy is disabled" do
    repository.update!(main_branch_repair_blocks_work: true)
    repair_job = Factories.job_record(user: user, repository: repository)
    repair_workflow = described_class.instantiate(kind: "main_branch_repair", job: repair_job)
    repository.update!(main_branch_repair_blocks_work: false)
    first = Factories.job_record(user: user, repository: repository, issue_number: 101, state: "approved")
    second = Factories.job_record(user: user, repository: repository, issue_number: 102, state: "approved")
    train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)

    bundle = described_class.instantiate(kind: "job_bundle", job: first, artifacts: { "merge_train_id" => train.id })
    gate_result = WorkUnits::Gates::ActiveWorkLock.call(bundle.work_unit)

    expect(repair_workflow.work_unit.work_unit_locks.pluck(:lock_key)).to include("repository:#{repository.id}")
    expect(gate_result).to be_pass
  end

  it "rolls back landing unit launches when another active unit owns a member lock" do
    first = Factories.job_record(user: user, repository: repository, issue_number: 101, state: "approved")
    second = Factories.job_record(user: user, repository: repository, issue_number: 102, state: "approved")
    train = MergeTrain.create!(repository: repository, base_branch: repository.default_branch, priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)
    owner = described_class.instantiate(kind: "ci_failure", job: first)
    owner.work_unit.update!(state: "running")

    expect {
      described_class.instantiate(kind: "job_bundle", job: second, artifacts: { "merge_train_id" => train.id })
    }.to raise_error(WorkUnits::Launcher::LockConflict) { |error| expect(error.lock_key).to eq("job:#{first.id}") }

    expect(Workflow.where(trigger_kind: "merge_train").count).to eq(0)
    expect(WorkUnit.where(kind: "job_bundle").count).to eq(0)
  end

  it "preempts active CI repair when a rebase starts for the same job" do
    ci_repair = described_class.instantiate(
      kind: "ci_failure",
      job: job,
      artifacts: { "head_sha" => "head123", "base_sha" => "base123" }
    )
    ci_repair.update!(state: "running")
    ci_repair.work_unit.update!(state: "running")

    rebase = described_class.instantiate(kind: "rebase", job: job, base_branch: "main")

    expect(ci_repair.reload).to be_cancelled
    expect(ci_repair.artifact("cancelled_reason")).to eq(Workflow::SUPERSEDED_BY_REBASE_REASON)
    expect(ci_repair.artifact("preemption_reason")).to eq("superseded_by_rebase")
    expect(ci_repair.work_unit.reload).to have_attributes(
      state: "cancelled",
      preemption_reason: "superseded_by_rebase",
      preempted_by_work_unit: rebase.work_unit
    )
  end

  it "snapshots known ref metadata onto the intent and unit" do
    job.update!(branch_name: "syrus/job-#{job.id}")

    workflow = described_class.instantiate(
      kind: "rebase",
      job: job,
      artifacts: { "delivery_track" => "default" },
      base_branch: "syrus/parent"
    )
    unit = workflow.work_unit
    intent = unit.work_intent

    expect(intent).to have_attributes(
      delivery_track: "default",
      source_repository: repository,
      source_remote_kind: "repository",
      source_ref: job.branch_name,
      target_repository: repository,
      target_remote_kind: "repository",
      target_ref: "syrus/parent"
    )
    expect(unit).to have_attributes(
      delivery_track: "default",
      source_repository: repository,
      source_remote_kind: "repository",
      source_ref: job.branch_name,
      target_repository: repository,
      target_remote_kind: "repository",
      target_ref: "syrus/parent"
    )
  end

  it "can use a specialized template while recording an existing workflow trigger kind" do
    workflow = described_class.instantiate(
      kind: "checkpoint_resume",
      job: job,
      artifacts: { "checkpoint_resume_steps" => %w[prepare summarize] }
    )

    expect(workflow.trigger_kind).to eq("retry")
    expect(workflow.work_unit.kind).to eq("checkpoint_resume")
    expect(workflow.steps.pluck(:kind)).to eq(%w[prepare summarize])
  end

  it "can create and start a workflow through the same funnel" do
    result = described_class.create_and_start!(kind: "manual_visual_review", job: job)

    expect(result.workflow).to be_persisted
    expect(result.workflow.work_unit).to have_attributes(kind: "manual_visual_review")
    expect(result).to be_started
    expect(result.intent).to eq(result.workflow.work_unit.work_intent)
    expect(result.work_unit).to eq(result.workflow.work_unit)
    expect(result.run).to be_queued
    expect(result.run.step).to eq(result.workflow.first_step)
  end

  it "starts an unstarted workflow on an available failover provider during admission" do
    user.update!(
      claude_oauth_token: "oat-test",
      codex_auth_mode: "api_key",
      codex_api_key: "sk-test"
    )
    ProviderRoutingRule.create!(
      scope_type: "user",
      scope_id: user.id,
      task_key: "initial",
      candidates: [ { "provider" => "claude" }, { "provider" => "codex" } ]
    )
    workflow = described_class.instantiate(kind: "initial", job: job, agent_provider: "claude")
    allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **_options|
      if provider == "claude"
        {
          state: "open",
          open: true,
          retry_after: 10.minutes.from_now.iso8601,
          evidence: { current: { observed_at: 1.minute.ago.iso8601 } }
        }
      end
    end

    result = described_class.start!(workflow)

    expect(result).to be_started
    expect(workflow.reload.agent_provider).to eq("codex")
    expect(result.run.agent_provider).to eq("codex")
    expect(workflow.artifact("provider_failover_decision")).to include(
      "original_provider" => "claude",
      "selected_provider" => "codex",
      "reason" => "provider_unavailable",
      "unavailable" => include(
        "provider" => "claude",
        "state" => "open",
        "retry_after" => kind_of(String),
        "observed_at" => kind_of(String)
      )
    )
  end

  it "runs a callback after workflow creation and before dispatch" do
    before_start = lambda do |workflow|
      expect(workflow).to be_persisted
      expect(workflow.runs).to be_empty
      workflow.set_artifact!("before_start", workflow.id)
    end

    result = described_class.create_and_start!(kind: "manual_visual_review", job:, before_start:)

    expect(result).to be_started
    expect(result.run.workflow.reload.artifact("before_start")).to eq(result.workflow.id)
  end

  it "can start an existing workflow through the launcher boundary" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)

    result = described_class.start!(workflow)

    expect(result.workflow).to eq(workflow)
    expect(result).to be_started
    expect(result.run).to be_queued
    expect(result.run.step).to eq(workflow.first_step)
  end

  it "repairs approved single-job landing work to landing before starting" do
    landing_job = Job.create!(
      user: user,
      owner_user: user,
      repository: repository,
      state: "implemented",
      issue_number: nil,
      external_pr_number: 2904,
      kind: "external_pr"
    )
    landing_job.update_columns(state: "approved", approved_at: 1.minute.ago, approved_via: "operator")
    workflow = described_class.instantiate(kind: "external_pr_merge", job: landing_job)

    result = described_class.start!(workflow)

    expect(result).to be_started
    expect(landing_job.reload).to be_landing
  end

  it "lets the work unit scheduler block a start before the first Run is created" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)
    workflow.work_unit.request_pause!

    expect {
      @result = described_class.start!(workflow)
    }.not_to change { Run.count }

    expect(@result).to be_blocked
    expect(@result.workflow).to eq(workflow)
    expect(@result.run).to be_nil
    expect(@result.reason).to eq("manual_pause")
    expect(@result.work_unit.reload).to have_attributes(state: "blocked", blocked_reason: "manual_pause")
  end

  it "schedules a recheck when a runtime gate blocks the launch" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)
    retry_at = 12.minutes.from_now
    gate_result = WorkUnits::GateResult.block(
      reason: WorkUnits::Gates::ProviderAvailability::REASON,
      retry_at: retry_at,
      details: { "provider" => "codex" }
    )
    allow(WorkUnits::Scheduler).to receive(:evaluate!).and_call_original
    allow(WorkUnits::Scheduler).to receive(:evaluate!).with(workflow.work_unit).and_return(gate_result)

    expect {
      @result = described_class.start!(workflow)
    }.not_to change { Run.count }

    expect(@result).to be_blocked
    expect(enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }.last[:at]).to be_within(2.seconds).of(retry_at.to_f)
  end

  it "does not schedule automatic rechecks for manual pauses" do
    workflow = described_class.instantiate(kind: "manual_visual_review", job: job)
    gate_result = WorkUnits::GateResult.block(
      reason: WorkUnits::Gates::ManualPause::REASON,
      details: { "pause_requested" => true }
    )
    allow(WorkUnits::Scheduler).to receive(:evaluate!).and_call_original
    allow(WorkUnits::Scheduler).to receive(:evaluate!).with(workflow.work_unit).and_return(gate_result)

    described_class.start!(workflow)

    expect(enqueued_jobs.map { |entry| entry[:job] }).not_to include(WorkflowPhaseAdmissionJob)
  end

  it "snapshots merge train members from the merge train artifact" do
    epic = Factories.epic(user: user, repository: repository)
    first = Factories.job_record(user: user, repository: repository, epic: epic)
    second = Factories.job_record(user: user, repository: repository, epic: epic)
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "main")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)

    workflow = described_class.instantiate(
      kind: "merge_train",
      job: second,
      artifacts: { "merge_train_id" => train.id }
    )

    expect(workflow.work_unit.work_unit_members.order(:id).map { |member| [ member.job_id, member.role ] }).to eq(
      [[ first.id, "primary" ], [ second.id, "member" ]]
    )
    expect(workflow.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly(
      "epic:#{epic.id}",
      "job:#{first.id}",
      "job:#{second.id}",
      "landing:repository:#{repository.id}"
    )
  end

  it "uses maintenance-scoped locks for stack rebase workflows" do
    epic = Factories.epic(user: user, repository: repository)
    parent = Factories.job_record(user: user, repository: repository, epic: epic)
    child = Factories.job_record(user: user, repository: repository, epic: epic, parent_job: parent)

    workflow = described_class.instantiate(kind: "stack_rebase", job: child, base_branch: parent.branch_name || "main")

    expect(workflow.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly(
      "maintenance:rebase:job:#{child.id}",
      "maintenance:stack_rebase:epic:#{epic.id}"
    )
  end

  it "locks every Job and Epic participating in a cross-Epic stack rebase" do
    allow(Feature).to receive(:early_epic_dependency_execution_enabled?).and_return(true)
    upstream = Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear")
    downstream = Factories.epic(user: user, repository: repository, epic_dependency_policy: "linear")
    EpicDependency.create!(epic: downstream, depends_on_epic: upstream)
    parent = Factories.job_record(user: user, repository: repository, epic: upstream, branch_name: "upstream", pr_number: 71)
    child = Factories.job_record(
      user: user, repository: repository, epic: downstream, parent_job: parent,
      branch_name: "downstream", pr_number: 72
    )

    workflow = described_class.instantiate(kind: "stack_rebase", job: child, base_branch: parent.branch_name)

    expect(workflow.work_unit.work_unit_members.order(:id).pluck(:job_id)).to contain_exactly(parent.id, child.id)
    expect(workflow.work_unit.work_unit_locks.pluck(:lock_key)).to contain_exactly(
      "maintenance:rebase:job:#{parent.id}",
      "maintenance:rebase:job:#{child.id}",
      "maintenance:stack_rebase:epic:#{upstream.id}",
      "maintenance:stack_rebase:epic:#{downstream.id}"
    )
  end

  # NY43: a workflow-less unit (an emergency merge) is still started through
  # WorkUnit#mark_running!, so it holds its definition's lock keys like any
  # other unit and no second owner of the Job's lock can run beside it.
  describe ".start_workflowless!" do
    it "starts a running unit with its lock keys and no Workflow" do
      unit = described_class.start_workflowless!(kind: "emergency_land", job: job)

      expect(unit).to have_attributes(kind: "emergency_land", state: "running", workflow_id: nil)
      expect(unit.work_unit_locks.active.pluck(:lock_key)).to include("job:#{job.id}")
      expect(unit.work_intent).to have_attributes(kind: "emergency_land", scope_type: "job", scope_id: job.id)
    end

    it "refuses a definition that runs a Workflow" do
      expect { described_class.start_workflowless!(kind: "initial", job: job) }.to raise_error(ArgumentError)
    end
  end
end
