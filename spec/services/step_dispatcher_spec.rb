require "rails_helper"

# `Factories.job_with_run` (unlike `Factories.job_record`) drives the real
# create_initial_run path, so it already owns one active "initial"
# WorkUnit before these specs attach a second, manually-controlled
# Workflow to exercise StepDispatcher in isolation. Since the change that made
# active_dedup_key unique per (scope, kind), that stale sibling must be
# cancelled through a real `update!` (not `update_columns`, which would
# skip the callback that clears the key) before attaching the new one.
module StepDispatcherSpecAttachWorkUnit
  def enable_distributed_workflow_dag!(repository)
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    repository.update!(distributed_workflow_dag_enabled: true)
  end

  # Grader fan-out admission falls back to this host's CPU-derived capacity
  # when no worker heartbeat is live. Pin it so sibling-parallelism examples
  # do not depend on how many cores the machine running the suite has.
  def stub_grader_fanout_capacity!(host_capacity = 8)
    allow(RunHostAdmissionCapacity).to receive(:host_compute_capacity).and_return(host_capacity)
  end

  def attach_work_unit(workflow, state: "queued", **options)
    WorkUnit
      .joins(:work_unit_members)
      .where(work_unit_members: { job_id: workflow.job_id }, state: WorkUnits::Ownership::ACTIVE_STATES)
      .where.not(workflow_id: workflow.id)
      .find_each do |other_unit|
        other_unit.work_unit_locks.active.find_each(&:release!)
        other_unit.update!(state: "cancelled", finished_at: Time.current)
      end

    WorkUnitsSpecHelpers.instance_method(:attach_work_unit).bind_call(self, workflow, state: state, **options)
  end
end

RSpec.describe StepDispatcher, :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job) { Factories.job }
  let!(:workflow) { Workflow.create!(job: job, trigger_kind: "initial") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "summarize", position: 1) }
  let!(:s3) { Step.create!(workflow: workflow, kind: "pr_open",   position: 2) }

  before do
    s1.update!(next_step_id: s2.id)
    s2.update!(next_step_id: s3.id)
  end

  describe ".run_provider_candidate_for" do
    it "records panel execution instead of launching one ordinary candidate for a panel-routed review step" do
      (job.owner_user || job.user).update!(claude_oauth_token: "oat-test", codex_api_key: "sk-test")
      review_step = Step.create!(workflow: workflow, kind: "security_review", position: 3)
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        trigger: { type: "step", kind: "security_review" },
        action: {
          strategy: "panel",
          candidates: [ { provider: "claude" }, { provider: "codex" } ],
          consensus: "majority",
          on_unavailable: "drop",
          min_members: 1
        }
      )
      allow(App::ProviderAvailability).to receive(:for_user).and_return(state: "available")

      candidate = described_class.run_provider_candidate_for(review_step, workflow)

      expect(candidate.provider).to eq(workflow.agent_provider)
      expect(review_step.reload.details.fetch("panel_execution")).to include(
        "members" => contain_exactly(include("provider" => "claude"), include("provider" => "codex")),
        "consensus" => "majority",
        "min_members" => 1,
        "disposition" => "proceed"
      )
      expect(workflow.reload.artifact("agent_provider_routing_decision")).to be_nil

      # Each member's availability must independently affect the recorded panel.
      %w[claude codex].each_with_index do |unavailable, index|
        allow(App::ProviderAvailability).to receive(:for_user) do |_, provider, **|
          { state: provider == unavailable ? "rate_limited" : "available" }
        end
        next_review = Step.create!(workflow: workflow, kind: "security_review", position: 4 + index)
        selected = described_class.run_provider_candidate_for(next_review, workflow)

        expect(selected.provider).to eq(unavailable == "claude" ? "codex" : "claude")
        expect(next_review.reload.details.fetch("panel_execution")).to include(
          "members" => contain_exactly(include("provider" => selected.provider)),
          "dropped_members" => contain_exactly(include("provider" => unavailable)),
          "disposition" => "drop"
        )
      end
    end
  end

  # Regression: with the Workflow's provider under its pause threshold, the
  # WorkUnit provider gate judged a review panel member by that provider and
  # asked the single-provider selector for a failover. A panel route has
  # none, so the selector raised out of the dispatcher's success handoff and
  # the member sat queued with no Run -- the reconciler's resume hit the same
  # exception.
  describe ".create_run_and_enqueue for a review panel member" do
    let(:owner) { job.owner_user || job.user }
    let!(:unit) { attach_work_unit(workflow, state: "running") }

    before do
      owner.update!(claude_oauth_token: "oat-test", codex_api_key: "sk-test",
                    provider_availability_pause_thresholds: { "claude" => 10 })
      workflow.update!(state: "running", started_at: 2.minutes.ago, agent_provider: "claude")
      s1.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude",
                      state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      ProviderRoutingRule.create!(
        scope_type: "repository", scope_id: job.repository_id,
        trigger: { type: "step", kind: "adversarial_review" },
        action: {
          strategy: "panel", candidates: [ { provider: "claude" }, { provider: "codex" } ],
          consensus: "majority", on_unavailable: "drop", min_members: 1
        }
      )
      # Usage probes would reach the providers' APIs.
      allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
      allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
      allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
        if provider == "claude"
          { provider: "claude", state: "available", usage: { remaining_percent: 4.0 } }
        else
          { provider: provider, state: "available" }
        end
      end
    end

    def member_on(provider)
      Step.create!(
        workflow: workflow, kind: "adversarial_review", position: workflow.steps.maximum(:position).to_i + 1,
        details: { "panel_member" => true, "panel_id" => "routing-rule-1", "provider" => provider }
      )
    end

    it "starts a member whose own provider is available" do
      member = member_on("codex")

      run = described_class.create_run_and_enqueue(member, workflow)

      expect(run).to have_attributes(step_id: member.id, agent_provider: "codex")
      expect(unit.reload.blocked_reason).to be_nil
    end

    it "holds a member whose own provider is under its pause threshold" do
      member = member_on("claude")

      expect(described_class.create_run_and_enqueue(member, workflow)).to be_nil

      expect(member.runs).to be_empty
      expect(unit.reload).to have_attributes(state: "blocked", blocked_reason: "provider_availability")
      expect(unit.blocked_details).to include("provider" => "claude", "phase_step_id" => member.id)
    end
  end

  describe ".fail_from" do
    it "expands a retry_until failure branch after the bounded grader loop exhausts" do
      train_workflow = Workflows::MergeTrain.instantiate(
        job: job,
        artifacts: { "merge_train_id" => MergeTrain.create!(repository: job.repository, priority: job.priority, base_branch: "main").id }
      )
      train_workflow.update!(state: "running")
      collect = train_workflow.steps.find_by!(kind: "grader_collect")
      collect.previous_step.update_columns(iteration: AppSetting.grade_max_iterations)
      collect.update_columns(
        state: "failed",
        iteration: AppSetting.grade_max_iterations,
        finished_at: Time.current
      )
      AppSetting.grade_max_iterations.times do |index|
        repair = Step.create!(
          workflow: train_workflow,
          kind: "landing_fix",
          position: 0,
          iteration: index + 1,
          loop_id: collect.loop_id,
          state: "succeeded"
        )
        LandingRepairOutcome.record!(step: repair, outcome: "committed_repair")
      end
      described_class.fail_from(collect)

      inserted = train_workflow.reload.steps.where("position > ?", collect.position).order(:position).limit(5)
      expect(inserted.pluck(:kind)).to eq(%w[merge_train_agent prepare grader_fanout grader_collect merge_train_land])
      expect(inserted.last.position).to be > inserted.find { |step| step.kind == "grader_collect" }.position
      land_steps = train_workflow.steps.where(kind: "merge_train_land").order(:position)
      expect(land_steps.size).to eq(2)
      expect(land_steps.first).to be_queued
      expect(land_steps.last).to be_cancelled
      expect(land_steps.first.depends_on_ids).to eq([ inserted.find { |step| step.kind == "grader_collect" }.id ])
      expect(train_workflow).to be_running
    end
  end

  def clear_live_worker_queues!
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
  end

  def live_capable_worker_queue!(queue_name, capabilities:, hostname: "syrus-worker-1")
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: hostname,
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => [ queue_name ], "capabilities" => capabilities },
      name: "#{hostname}:1",
      pid: 123,
      created_at: Time.current
    )
  end

  describe ".start_workflow" do
    it "creates a Run on the first step" do
      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)
      expect(s1.runs.last.trigger_kind).to eq("initial")
      expect(s1.runs.last.agent_provider).to eq("claude")
    end

    it "copies the workflow agent_provider onto created Runs" do
      workflow.update!(agent_provider: "codex")
      described_class.start_workflow(workflow)
      expect(s1.runs.last.agent_provider).to eq("codex")
    end

    it "copies the workflow model/effort_level onto created Runs" do
      workflow.update!(model: "opus", effort_level: "high")
      described_class.start_workflow(workflow)
      expect(s1.runs.last.model).to eq("opus")
      expect(s1.runs.last.effort_level).to eq("high")
    end

    it "leaves Run model/effort_level nil when the workflow has none set" do
      described_class.start_workflow(workflow)
      expect(s1.runs.last.model).to be_nil
      expect(s1.runs.last.effort_level).to be_nil
    end

    # Regression: the stored block carried every live worker's full
    # capability report. On a production pool that was 265 KB of JSON on the
    # WorkUnit, and the lock check that re-read it ran out of sort memory on
    # every recheck, so the Workflow could never start again.
    it "stores only each live worker's summary when no capable worker is live" do
      clear_live_worker_queues!
      live_capable_worker_queue!("runs", capabilities: { "os" => [ "linux" ] })
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )

      described_class.start_workflow(workflow)

      # The WorkUnit's blocked_details is recorded from these same details.
      workers = workflow.reload.artifact("start_blocked_details").fetch("live_workers")
      expect(workers).not_to be_empty
      expect(workers).to all(satisfy { |worker| !worker.key?("capabilities") && !worker.key?("capability_diagnostics") })
      expect(workers.first).to include("hostname", "eligible" => false)
    end

    it "blocks capability-specific workflows before creating the first Run when no compatible worker is live" do
      clear_live_worker_queues!
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "explicit"
      )

      clear_enqueued_jobs
      expect {
        described_class.start_workflow(workflow)
      }.not_to change { s1.runs.count }

      expect(workflow.reload.artifact("start_blocked_reason")).to eq(RunQueueResolver::BLOCKED_OUTCOME)
      expect(workflow.artifact("start_blocked_details")).to include(
        "queue_name" => "runs-macos-arm64",
        "requirements" => { "os" => [ "macos" ] },
        "reason" => "no_live_worker_for_capabilities",
        "phase_step_kind" => "implement"
      )
      expect(workflow.artifact("run_queue_admission_decision")).to include(
        "queue_name" => "runs-macos-arm64",
        "blocked" => true
      )
      expect(enqueued_jobs).to include(
        include("job_class" => "WorkflowPhaseAdmissionJob", "queue_name" => "control_plane")
      )
    end

    it "routes pinned implementation and review starts to the planned primary capability queue" do
      clear_live_worker_queues!
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] }
      )

      %w[implement security_review adversarial_review].each do |step_kind|
        pinned_workflow = Workflow.create!(
          job: job,
          trigger_kind: "initial",
          planned_execution_capabilities: { "os" => [ "macos" ] },
          planned_execution_source: "inferred"
        )
        first_step = Step.create!(workflow: pinned_workflow, kind: step_kind, position: 0)
        clear_enqueued_jobs

        expect {
          described_class.start_workflow(pinned_workflow)
        }.to change { first_step.runs.count }.by(1)

        expect(enqueued_jobs).to include(
          include("job_class" => "RunJob", "queue_name" => "runs-macos-arm64")
        )
        expect(pinned_workflow.reload.artifact("run_queue_admission_decision")).to include(
          "queue_name" => "runs-macos-arm64",
          "requirements" => { "os" => [ "macos" ] },
          "step_kind" => step_kind,
          "blocked" => false
        )
      end
    end

    it "honors compatible storage-affinity queues during pre-Run capability admission" do
      clear_live_worker_queues!
      workflow.update!(
        worker_storage_key: "storage-mac",
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "inferred"
      )
      live_capable_worker_queue!(
        "resume-storage-mac",
        capabilities: { "os" => [ "macos" ] }
      )

      clear_enqueued_jobs
      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)

      expect(enqueued_jobs).to include(
        include("job_class" => "RunJob", "queue_name" => "resume-storage-mac")
      )
      expect(workflow.reload.artifact("run_queue_admission_decision")).to include(
        "queue_name" => "resume-storage-mac",
        "sticky_resume_queue" => true,
        "blocked" => false
      )
      expect(workflow.artifact("run_queue_admission_decision").dig("live_workers", 0)).to include("capabilities")
      expect(workflow.artifact("run_queue_admission_decisions").last.dig("live_workers", 0)).not_to include(
        "capabilities", "capability_diagnostics"
      )
    end

    it "keeps control-plane workflow phases on broad compute queues for macOS-planned workflows" do
      clear_live_worker_queues!
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "inferred"
      )
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)

      clear_enqueued_jobs
      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)

      expect(enqueued_jobs).to include(
        include("job_class" => "RunJob", "queue_name" => "runs")
      )
      expect(workflow.reload.artifact("run_queue_admission_decision")).to include(
        "queue_name" => "runs",
        "requirements" => { "os" => [ "linux" ] },
        "placement_policy" => Step::PlacementPolicy::CONTROL_PLANE,
        "blocked" => false
      )
    end

    it "keeps default Linux workflows on the broad runs queue without requiring a live worker heartbeat" do
      clear_live_worker_queues!

      clear_enqueued_jobs
      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)

      expect(enqueued_jobs).to include(
        include("job_class" => "RunJob", "queue_name" => "runs")
      )
      expect(workflow.reload.artifact("run_queue_admission_decision")).to include(
        "queue_name" => "runs",
        "requirements" => { "os" => [ "linux" ] },
        "blocked" => false
      )
    end

    it "refreshes a default-backed workflow to the current repo provider before the first Run" do
      user = Factories.user(agent_provider: "claude", codex_api_key: "ck-test")
      repository = Factories.repository(user: user)
      default_job = Factories.job_record(user: user, repository: repository, state: "queued",
                                         agent_provider: "claude", job_provider_setting: "default")
      default_workflow = Workflow.create!(
        job: default_job,
        trigger_kind: "initial",
        agent_provider: "claude",
        artifacts: { "agent_provider_selection" => "default" }
      )
      first_step = Step.create!(workflow: default_workflow, kind: "implement", position: 0)
      user.update!(agent_provider: "codex")

      described_class.start_workflow(default_workflow)

      expect(default_workflow.reload.agent_provider).to eq("codex")
      expect(first_step.runs.last.agent_provider).to eq("codex")
    end

    it "prefers a repository-scoped default routing rule over a user-scoped one when refreshing a default-backed workflow" do
      # Regression: with a repo-scoped and a user-scoped default routing
      # rule both in play, the repo rule must win the refresh.
      user = Factories.user(agent_provider: "claude", codex_api_key: "ck-test")
      repository = Factories.repository(user: user)
      ProviderRoutingRule.create!(scope_type: "repository", scope_id: repository.id, task_key: "default", candidates: [ { "provider" => "codex" } ])
      default_job = Factories.job_record(user: user, repository: repository, state: "queued",
                                         agent_provider: "claude", job_provider_setting: "default")
      default_workflow = Workflow.create!(
        job: default_job,
        trigger_kind: "initial",
        agent_provider: "claude",
        artifacts: { "agent_provider_selection" => "default" }
      )
      first_step = Step.create!(workflow: default_workflow, kind: "implement", position: 0)
      ProviderRoutingRule.create!(scope_type: "user", scope_id: user.id, task_key: "default", candidates: [ { "provider" => "claude" } ])

      described_class.start_workflow(default_workflow)

      expect(default_workflow.reload.agent_provider).to eq("codex")
      expect(first_step.runs.last.agent_provider).to eq("codex")
    end

    it "keeps explicit workflow provider overrides pinned when the default provider changes" do
      user = Factories.user(agent_provider: "claude", codex_api_key: "ck-test")
      repository = Factories.repository(user: user)
      default_job = Factories.job_record(user: user, repository: repository, state: "queued",
                                         agent_provider: "claude", job_provider_setting: "default")
      explicit_workflow = Workflow.create!(
        job: default_job,
        trigger_kind: "initial",
        agent_provider: "claude",
        artifacts: { "agent_provider_selection" => "explicit" }
      )
      first_step = Step.create!(workflow: explicit_workflow, kind: "implement", position: 0)
      user.update!(agent_provider: "codex")

      described_class.start_workflow(explicit_workflow)

      expect(explicit_workflow.reload.agent_provider).to eq("claude")
      expect(first_step.runs.last.agent_provider).to eq("claude")
    end

    it "does not persist a first-step adversarial_review provider override onto the workflow default" do
      allow(AgentProviders.for("claude")).to receive(:available_models).and_return([])
      allow(AgentProviders.for("codex")).to receive(:available_models).and_return([])
      handoff_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        state: "queued",
        agent_provider: "claude",
        job_provider_setting: "default"
      )
      handoff_workflow = Workflow.create!(
        job: handoff_job,
        trigger_kind: "coding_handoff",
        agent_provider: "claude",
        artifacts: { "agent_provider_selection" => "default" }
      )
      review_step = Step.create!(workflow: handoff_workflow, kind: "adversarial_review", position: 0)
      repair_step = Step.create!(workflow: handoff_workflow, kind: "coding_handoff_fix", position: 1)
      review_step.update!(next_step_id: repair_step.id)
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: handoff_job.repository_id,
        task_key: "coding_handoff",
        candidates: [ { "provider" => "claude", "model" => "workflow-model", "effort_level" => "medium" } ]
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: handoff_job.repository_id,
        trigger: { type: "step", kind: "adversarial_review" },
        conditions: { workflow_trigger_kind: [ "coding_handoff" ] },
        action: {
          strategy: "fallback_order",
          candidates: [ { "provider" => "codex", "model" => "review-model", "effort_level" => "high" } ]
        }
      )

      described_class.start_workflow(handoff_workflow)

      run = review_step.runs.last
      expect(run.agent_provider).to eq("codex")
      expect(run.model).to eq("review-model")
      expect(run.effort_level).to eq("high")
      expect(handoff_workflow.reload.agent_provider).to eq("claude")
      expect(handoff_workflow.model).to eq("workflow-model")
      expect(handoff_workflow.effort_level).to eq("medium")
    end

    it "freezes the workflow provider after the first agentic Run exists" do
      user = Factories.user(agent_provider: "claude", codex_api_key: "ck-test")
      repository = Factories.repository(user: user)
      default_job = Factories.job_record(user: user, repository: repository, state: "running",
                                         agent_provider: "claude", job_provider_setting: "default")
      default_workflow = Workflow.create!(
        job: default_job,
        trigger_kind: "initial",
        state: "running",
        agent_provider: "claude",
        artifacts: { "agent_provider_selection" => "default" }
      )
      implement = Step.create!(workflow: default_workflow, kind: "implement", position: 0, state: "succeeded")
      summarize = Step.create!(workflow: default_workflow, kind: "summarize", position: 1)
      implement.runs.create!(
        job: default_job,
        trigger_kind: default_workflow.trigger_kind,
        agent_provider: "claude",
        state: "succeeded",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      user.update!(agent_provider: "codex")

      described_class.create_run_and_enqueue(summarize, default_workflow)

      expect(default_workflow.reload.agent_provider).to eq("claude")
      expect(summarize.runs.last.agent_provider).to eq("claude")
    end

    it "is idempotent — won't double-create a Run" do
      described_class.start_workflow(workflow)
      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }
    end

    it "does not create a duplicate Run when the step already has an active Run" do
      existing = s1.runs.create!(
        job: job,
        user: job.user,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider
      )

      expect {
        result = described_class.create_run_and_enqueue(s1, workflow)
        expect(result).to be_nil
      }.not_to change { s1.runs.count }
      expect(existing.reload).to be_queued
    end

    it "does not create an obsolete Run on a terminal Step" do
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        result = described_class.create_run_and_enqueue(s1, workflow)
        expect(result).to be_nil
      }.not_to change { s1.runs.count }
    end

    it "locks the step's ancestry top down before creating a Run (NY40)" do
      allow(Lineage).to receive(:lock!).and_call_original
      previous_mode = Syrus::LockOrder::Checker.mode
      Syrus::LockOrder::Checker.mode = :raise

      described_class.create_run_and_enqueue(s1, workflow)

      expect(Lineage).to have_received(:lock!).with(s1)
      expect(s1.runs.count).to eq(1)
    ensure
      Syrus::LockOrder::Checker.mode = previous_mode
    end

    it "holds ordinary Epic child workflows while an Epic-wide workflow is active" do
      epic = Factories.epic(user: job.user, repository: job.repository)
      keeper_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 101)
      job.update!(epic: epic)
      keeper = Workflow.create!(job: keeper_job, trigger_kind: "stack_rebase")
      keeper.update_columns(state: "running", started_at: 1.minute.ago)
      attach_work_unit(keeper, member_jobs: [ keeper_job, job ])

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload).to be_queued
      expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::EPIC_WIDE_BLOCK_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "blocking_workflow_id" => keeper.id,
        "blocking_trigger_kind" => "stack_rebase"
      )
    end

    # Decided (Epic-wide vs member work): neither preempts the other. An
    # Epic-wide workflow used to start while a member's own workflow ran, and
    # the reconciler then cancelled the member's running work.
    describe "an Epic-wide workflow and running member work" do
      def epic_with_member(member_state)
        epic = Factories.epic(user: job.user, repository: job.repository)
        member_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 103)
        job.update!(epic: epic)
        member = Workflow.create!(job: member_job, trigger_kind: "initial")
        member.update_columns(state: member_state, started_at: member_state == "running" ? 1.minute.ago : nil)
        attach_work_unit(member, state: member_state == "running" ? "running" : "queued", member_jobs: [ member_job ])
        workflow.update!(trigger_kind: "stack_rebase")
        member
      end

      it "waits until no member workflow is running" do
        member = epic_with_member("running")

        expect {
          described_class.start_workflow(workflow)
        }.not_to change { Run.count }

        expect(workflow.reload).to be_queued
        expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::EPIC_MEMBER_WORK_BLOCK_REASON)
        expect(workflow.artifact("start_blocked_details")).to include("blocking_workflow_id" => member.id)
        expect(member.reload).to be_running
      end

      # Members already wait while Epic-wide work is queued or running; if the
      # Epic-wide workflow also waited for queued members, the two would wait
      # for each other forever.
      it "is not held up by member work that is only queued" do
        epic_with_member("queued")

        described_class.start_workflow(workflow)

        expect(workflow.reload.artifact("start_blocked_reason")).not_to eq(StepDispatcher::EPIC_MEMBER_WORK_BLOCK_REASON)
      end
    end

    it "cancels a second Epic-wide workflow before it starts" do
      epic = Factories.epic(user: job.user, repository: job.repository)
      keeper_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 102)
      job.update!(epic: epic)
      keeper = Workflow.create!(job: keeper_job, trigger_kind: "stack_rebase")
      keeper.update_columns(state: "running", started_at: 1.minute.ago)
      attach_work_unit(keeper, member_jobs: [ keeper_job, job ])
      workflow.update!(trigger_kind: "merge_train", artifacts: { "merge_train_id" => 123 })

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload).to be_cancelled
      expect(workflow.artifact("start_cancelled_reason")).to eq(StepDispatcher::EPIC_WIDE_BLOCK_REASON)
      expect(workflow.artifact("start_cancelled_details")).to include(
        "blocking_workflow_id" => keeper.id,
        "blocking_trigger_kind" => "stack_rebase"
      )
    end

    it "threads parent_session_id + prompt through to the first Run" do
      described_class.start_workflow(workflow, parent_session_id: "S-prior", prompt: "carry-over")
      run = s1.runs.last
      expect(run.parent_session_id).to eq("S-prior")
      expect(run.prompt).to eq("carry-over")
    end

    it "does not create the first Run while the job is manually paused" do
      unit = attach_work_unit(workflow)
      JobManualPause.pause!(job, by_user: job.user)

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(workflow.artifact("pause_kind")).to eq("manual")
      expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(workflow.artifact("start_blocked_next_check_at")).to be_nil
      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: "manual_pause",
        blocked_until: nil
      )
      expect(unit.blocked_details).to include(
        "reason" => StepDispatcher::MANUAL_PAUSE_REASON,
        "start_blocked_reason" => StepDispatcher::MANUAL_PAUSE_REASON
      )
    end

    it "still preserves manual pause when workflow admission control is disabled" do
      AppSetting.current.update!(workflow_admission_control_enabled: false)
      job.pause_manually!(by_user: job.user)

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
    end

    it "uses work unit pause requests for manual pause" do
      unit = attach_work_unit(workflow)
      unit.request_pause!

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(job.reload.manual_paused?).to be false
      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(unit.reload).to have_attributes(state: "blocked", blocked_reason: "manual_pause")
    end

    it "does not create the first Run when provider usage is below the user's provider threshold" do
      unit = attach_work_unit(workflow)
      workflow.update!(agent_provider: "codex")
      job.user.update!(
        provider_availability_pause_thresholds: { "codex" => 10 },
        codex_usage_status: "warning",
        codex_usage_observed_at: Time.current,
        codex_usage_snapshot: {
          "remaining_percent" => 9.0,
          "primary" => {
            "label" => "weekly",
            "remaining_percent" => 9.0,
            "used_percent" => 91.0,
            "reset_at" => 1.hour.from_now.iso8601
          }
        }
      )

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
      expect(workflow.artifact("pause_kind")).to eq("provider_availability")
      expect(workflow.artifact("start_blocked_details")).to include(
        "provider" => "codex",
        "threshold_percent" => 10,
        "remaining_percent" => 9.0
      )
      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: "provider_availability"
      )
      expect(unit.blocked_until).to be_present
      expect(unit.blocked_details).to include(
        "provider" => "codex",
        "start_blocked_reason" => StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON
      )
      expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
    end

    it "keeps the same provider pause path when every routed candidate is unavailable" do
      attach_work_unit(workflow)
      job.user.update!(provider_availability_pause_thresholds: { "claude" => 10, "codex" => 10 })
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: "initial",
        candidates: [
          { "provider" => "claude" },
          { "provider" => "codex" }
        ]
      )
      allow(App::ProviderAvailability).to receive(:for_user).and_call_original
      allow(App::ProviderAvailability).to receive(:for_user).with(job.user, "claude", now: anything).and_return(
        { provider: "claude", state: "open", open: true, retry_after: 20.minutes.from_now.iso8601 }
      )
      allow(App::ProviderAvailability).to receive(:for_user).with(job.user, "codex", now: anything).and_return(
        { provider: "codex", state: "rate_limited", open: true, retry_after: 20.minutes.from_now.iso8601 }
      )

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "provider" => "claude",
        "reason" => "provider_unavailable"
      )
      expect(workflow.artifact("start_blocked_details").dig("provider_failover_decision", "exhausted")).to be true
      expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
    end

    it "still preserves provider availability pause when workflow admission control is disabled" do
      AppSetting.current.update!(workflow_admission_control_enabled: false)
      workflow.update!(agent_provider: "codex")
      job.user.update!(
        provider_availability_pause_thresholds: { "codex" => 10 },
        codex_usage_status: "warning",
        codex_usage_observed_at: Time.current,
        codex_usage_snapshot: { "remaining_percent" => 9.0 }
      )

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
      expect(workflow.artifact("start_blocked_details")).to include("provider" => "codex")
    end

    it "does not provider-pause when the user's provider threshold is zero" do
      workflow.update!(agent_provider: "codex")
      job.user.update!(
        provider_availability_pause_thresholds: { "codex" => 0 },
        codex_usage_status: "exhausted",
        codex_usage_observed_at: Time.current,
        codex_usage_snapshot: { "remaining_percent" => 0.0 }
      )

      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)
    end

    it "cancels an unstarted workflow when the job closed after workflow creation" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "operator_cancelled")

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload).to be_cancelled
      expect(s1.reload).to be_cancelled
      expect(s2.reload).to be_cancelled
      expect(s3.reload).to be_cancelled
      expect(workflow.artifact("start_cancelled_reason")).to eq("job_closed")
    end

    it "starts a deploy workflow on a closed job that landed (redeploy)" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged", landed_sha: "abc123")
      workflow.update_columns(trigger_kind: "deploy")

      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)

      expect(workflow.reload).not_to be_cancelled
    end

    it "still cancels a deploy workflow on a closed job with no landed_sha" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "operator_cancelled", landed_sha: nil)
      workflow.update_columns(trigger_kind: "deploy")

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }

      expect(workflow.reload).to be_cancelled
      expect(workflow.artifact("start_cancelled_reason")).to eq("job_closed")
    end

    it "does not create a Run while dependencies are unsatisfied" do
      prerequisite = Factories.job_with_run(repository: job.repository, issue_number: 99)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }
    end

    it "warns when a non-rebase workflow is left queued by an unresolved stack dependency" do
      JobDependency.create!(
        job: job,
        source: "manual",
        unresolved_owner: job.repository.owner,
        unresolved_repo: job.repository.name,
        unresolved_number: 999
      )

      expect(Rails.logger).to receive(:warn).with(
        include(
          "[StepDispatcher] workflow #{workflow.id} (initial) left queued with 0 runs:",
          "stack_dependencies_not_ready",
          "job_id=#{job.id}"
        )
      )

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { Run.count }
      expect(workflow.reload).to be_queued
    end

    it "starts once dependencies are satisfied" do
      prerequisite = Factories.job(repository: job.repository, issue_number: 99)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")
      attach_work_unit(workflow)

      # Closing the prerequisite successfully now starts dependents eagerly
      # (Job#start_dependent_jobs_after_successful_close), rather than
      # waiting for a later explicit re-dispatch.
      expect {
        prerequisite.close_with_reason!("pr_merged")
      }.to change { s1.runs.count }.by(1)

      expect(s1.runs.count).to eq(1)
      expect {
        described_class.start_workflow(workflow)
      }.not_to change { s1.runs.count }
    end

    context "when the job is locked by Coding Mode" do
      def enable_coding_mode!(enabled: true)
        feature = Feature.find_or_create_by!(slug: "coding_mode") do |record|
          record.category = "Labs"
          record.name = "Coding Mode"
        end
        feature.update!(enabled: enabled)
      end

      it "leaves the workflow queued and does not create a Run when the flag is on" do
        enable_coding_mode!
        chat = ChatSession.create!(user: job.user)
        job.update!(state: "coding", linked_chat_id: chat.id)

        expect {
          described_class.start_workflow(workflow)
        }.not_to change { Run.count }

        expect(workflow.reload).to be_queued
      end

      it "logs an info message when blocked by coding mode lock" do
        enable_coding_mode!
        chat = ChatSession.create!(user: job.user)
        job.update!(state: "coding", linked_chat_id: chat.id)

        expect(Rails.logger).to receive(:info).with(include("held", "in coding state"))
        described_class.start_workflow(workflow)
      end

      it "starts the workflow normally when the feature flag is off even if the job is in coding state" do
        enable_coding_mode!(enabled: false)
        chat = ChatSession.create!(user: job.user)
        job.update!(state: "coding", linked_chat_id: chat.id)

        expect {
          described_class.start_workflow(workflow)
        }.to change { s1.runs.count }.by(1)
      end

      it "starts queued workflows after the lock is released via release_coding_mode_takeover!" do
        enable_coding_mode!
        chat = ChatSession.create!(user: job.user)
        job.update!(state: "coding", linked_chat_id: chat.id)
        attach_work_unit(workflow)
        described_class.start_workflow(workflow)
        expect(s1.runs.reload.count).to eq(0)

        job.release_coding_mode_takeover!

        expect(s1.runs.reload.count).to eq(1)
      end

      it "starts a new workflow after handoff when linked_chat_id has been cleared" do
        enable_coding_mode!
        chat = ChatSession.create!(user: job.user)
        job.update!(state: "coding", linked_chat_id: chat.id)

        # Simulate complete_coding_handoff!: job is now :implemented and the
        # originating chat id has moved into coding_handoff workflow artifacts.
        job.update!(state: "implemented", linked_chat_id: nil)
        handoff_workflow = Workflow.create!(job: job, trigger_kind: "coding_handoff")
        step = Step.create!(workflow: handoff_workflow, kind: "grader_fanout", position: 0)

        expect {
          described_class.start_workflow(handoff_workflow)
        }.to change { step.runs.count }.by(1)
      end
    end

    it "cancels blocked rebase workflows instead of leaving them active with no Run" do
      prerequisite = Factories.job_record(repository: job.repository, issue_number: 99, state: "closed", closure_reason: "pr_closed")
      blocked_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        issue_number: 100,
        state: "approved",
        pr_number: 100,
        branch_name: "syrus/issue-100-#{job.id}"
      )
      JobDependency.create!(job: blocked_job, depends_on_job: prerequisite, source: "manual")
      rebase = Workflows::Rebase.instantiate(job: blocked_job)

      expect(RebaseWorkflowSelector.active_for_stack?(blocked_job)).to be(false)

      expect(Rails.logger).not_to receive(:warn).with(include("dependency_failed", "workflow #{rebase.id}"))

      expect {
        described_class.start_workflow(rebase)
      }.not_to change { Run.count }

      expect(rebase.reload).to be_cancelled
      expect(rebase.artifact("start_blocked_reason")).to eq("dependency_failed")
      expect(rebase.steps.pluck(:state).uniq).to eq([ "cancelled" ])
      expect(RebaseWorkflowSelector.active_for_stack?(blocked_job)).to be(false)
    end

    it "starts on an open dependency PR after resolving it as the stack parent" do
      prerequisite = Factories.job(repository: job.repository, issue_number: 99)
      prerequisite.update!(branch_name: "syrus/issue-99-#{prerequisite.id}", pr_number: 99)
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "c" * 40)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)
      expect(job.reload.parent_job).to eq(prerequisite)
      expect(workflow.reload.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)).to eq(prerequisite.branch_name)
    end

    # Regression for the stack-child false-positive git-state-corruption bug:
    # RebaseTarget.branch_for recomputes the stack parent's branch live on
    # every new WorkflowWorkspace instance (one per Run/Step) unless it's
    # pinned. Without pinning, the parent closing mid-Workflow (e.g. it lands
    # while this child's own grade loop is still running) would silently
    # change what a later Run's Steps::Base#assert_branch_history_intact!
    # diffs against, even though the on-disk clone was never re-fetched to
    # match. Pinning at start_workflow time keeps the whole Workflow's base
    # ref fixed to what the initial clone actually used.
    it "keeps the pinned stack base branch stable even after the parent Job later closes" do
      prerequisite = Factories.job(repository: job.repository, issue_number: 99)
      prerequisite.update!(branch_name: "syrus/issue-99-#{prerequisite.id}", pr_number: 99)
      prerequisite.runs.create!(trigger_kind: "initial", agent_provider: prerequisite.agent_provider, head_sha: "c" * 40)
      JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")

      described_class.start_workflow(workflow)
      pinned_branch = workflow.reload.artifact(RebaseTarget::BASE_BRANCH_ARTIFACT)
      expect(pinned_branch).to eq(prerequisite.branch_name)

      prerequisite.update!(state: "closed", closure_reason: "pr_merged")

      expect(RebaseTarget.branch_for(job: job, workflow: workflow)).to eq(pinned_branch)
      expect(WorkflowWorkspace.base_ref_for(job, workflow: workflow)).to eq("origin/#{pinned_branch}")
    end

    it "starts landing workflows when redundant transitive dependencies resolve to one stack parent" do
      epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
      root = Factories.job_record(
        user: job.user, repository: job.repository, epic: epic, issue_number: 97, state: "approved",
        branch_name: "syrus/issue-97", pr_number: 97
      )
      root.runs.create!(trigger_kind: "initial", agent_provider: root.agent_provider, head_sha: "a" * 40)
      middle = Factories.job_record(
        user: job.user, repository: job.repository, epic: epic, issue_number: 98, state: "approved",
        branch_name: "syrus/issue-98", pr_number: 98
      )
      middle.runs.create!(trigger_kind: "initial", agent_provider: middle.agent_provider, head_sha: "b" * 40)
      JobDependency.create!(job: middle, depends_on_job: root, source: "manual")
      landing_job = Factories.job_record(
        user: job.user, repository: job.repository, epic: epic, issue_number: 99, state: "approved",
        branch_name: "syrus/issue-99", pr_number: 99
      )
      Factories.legacy_job_dependency(job: landing_job, depends_on_job: root)
      Factories.legacy_job_dependency(job: landing_job, depends_on_job: middle)
      auto_merge = Workflows::AutoMerge.instantiate(job: landing_job)
      first_step = auto_merge.first_step

      expect {
        described_class.start_workflow(auto_merge)
      }.to change { first_step.runs.count }.by(1)

      expect(auto_merge.reload).not_to be_failed
      expect(auto_merge.failure_reason).to be_nil
      expect(landing_job.reload.parent_job).to eq(middle)
    end

    # Admission now measures actual host pressure instead of predicting a
    # step's cost from resource profiles (see WorkflowAdmissionBudget). A
    # second medium-priority workflow is staggered once running agentic work
    # has already saturated the healthy-worker floor and the host itself is
    # under real, measured pressure.
    it "staggers medium-priority workflows when running agentic work has saturated the healthy-worker floor" do
      repository = job.repository
      WorkerHostHealthSample.create!(
        hostname: "worker-1",
        role: "worker",
        version: "test",
        observed_at: Time.current,
        cpu_pressure_some: 90.0,
        memory_used_percent: 40.0,
        raw_metrics: {}
      )

      existing = Workflows::Initial.instantiate(job: Factories.job_record(user: job.user, repository: repository, priority: "medium"))
      existing.update!(state: "running")
      existing_implement = existing.steps.find_by!(kind: "implement")
      existing_implement.update!(state: "running")
      existing_implement.runs.create!(
        job: existing.job,
        trigger_kind: existing.trigger_kind,
        agent_provider: existing.agent_provider,
        state: "running",
        started_at: 1.minute.ago
      )

      candidate = Workflows::Initial.instantiate(job: Factories.job_record(user: job.user, repository: repository, priority: "medium"))
      candidate_first = candidate.first_step

      expect {
        described_class.start_workflow(candidate)
      }.not_to change { candidate_first.runs.count }

      expect(candidate.reload).to be_queued
      expect(candidate.artifact("start_blocked_reason")).to eq(StepDispatcher::ADMISSION_BLOCK_REASON)
      expect(candidate.artifact("start_blocked_details")).to include(
        "action" => "delay_until",
        "reason" => "worker_host_pressure_high"
      )
      expect(candidate.artifact("start_blocked_details").fetch("details")).to include(
        "minimum_progress_floor_available" => false
      )
    end

    it "keeps landing workflows in the landing queue when first-run admission is delayed" do
      landing_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        state: "landing",
        issue_number: 77,
        pr_number: 77,
        branch_name: "syrus/issue-77",
        approved_at: 1.minute.ago,
        approved_via: "operator"
      )
      auto_merge = Workflows::AutoMerge.instantiate(job: landing_job)
      unit = attach_work_unit(auto_merge)
      first_step = auto_merge.first_step
      delay_until = 10.minutes.from_now
      decision = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "projected" => { "cpu_pressure" => 105.0 } },
        delay_until: delay_until,
        override: false,
        details: { "candidate_seconds" => 1800 }
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(decision)

      expect {
        described_class.start_workflow(auto_merge)
      }.not_to change { first_step.runs.count }

      expect(auto_merge.reload).to be_queued
      expect(auto_merge.failure_reason).to be_nil
      expect(auto_merge.artifact("start_blocked_reason")).to eq("landing start blocked: workflow admission budget")
      expect(auto_merge.artifact("pause_reason")).to be_nil
      expect(auto_merge.artifact("start_blocked_details")).to include(
        "action" => "delay_until",
        "reason" => "predicted_budget_pressure_high"
      )
      expect(auto_merge.artifact("workflow_admission_decision")).to include(
        "action" => "delay_until",
        "reason" => "predicted_budget_pressure_high"
      )
      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: "admission_control"
      )
      expect(unit.blocked_until).to be_within(2.seconds).of(delay_until)
      expect(unit.blocked_details).to include(
        "action" => "delay_until",
        "start_blocked_reason" => "landing start blocked: workflow admission budget"
      )
      expect(landing_job.reload).to be_landing
      expect(landing_job.landing_failure_reason).to be_nil
      expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
      expect(enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }.last[:at]).to be_within(2.seconds).of(delay_until.to_f)
      expect(enqueued_jobs.map { |entry| entry[:job] }).to include(LandingQueueProcessorJob)
      expect(enqueued_jobs.select { |entry| entry[:job] == LandingQueueProcessorJob }.last[:at]).to be_within(2.seconds).of(delay_until.to_f)
    end

    it "leaves non-landing workflows queued when first-run admission is delayed" do
      delay_until = 10.minutes.from_now
      decision = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "projected" => { "cpu_pressure" => 105.0 } },
        delay_until: delay_until,
        override: false,
        details: nil
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(decision)

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { s1.runs.count }

      expect(workflow.reload).to be_queued
      expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::ADMISSION_BLOCK_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "action" => "delay_until",
        "reason" => "predicted_budget_pressure_high"
      )
      expect(enqueued_jobs.map { |entry| entry[:job] }).not_to include(LandingQueueProcessorJob)
      recheck_jobs = enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }
      expect(recheck_jobs).to be_present
      expect(recheck_jobs.last[:args]).to eq([ workflow.id ])
      expect(recheck_jobs.last[:at]).to be_within(2.seconds).of(delay_until.to_f)
    end

    it "schedules exactly one recheck when a blocked non-landing workflow's start is retried before backoff expires" do
      clear_enqueued_jobs
      delay_until = 10.minutes.from_now
      decision = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "projected" => { "cpu_pressure" => 105.0 } },
        delay_until: delay_until,
        override: false,
        details: nil
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(decision)
      attach_work_unit(workflow)

      described_class.start_workflow(workflow)

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { s1.runs.count }

      recheck_jobs = enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }
      expect(recheck_jobs.size).to eq(1)
    end

    it "starts the workflow once the recheck job fires and admission pressure has cleared" do
      delay_until = 10.minutes.from_now
      blocked_decision = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "projected" => { "cpu_pressure" => 105.0 } },
        delay_until: delay_until,
        override: false,
        details: nil
      )
      admitted_decision = WorkflowAdmissionBudget::Decision.new(
        action: "admit_now",
        reason: "within_budget",
        pressure: { "projected" => { "cpu_pressure" => 10.0 } },
        delay_until: nil,
        override: false,
        details: nil
      )
      allow(WorkflowAdmissionBudget).to receive(:call).and_return(blocked_decision, admitted_decision)

      described_class.start_workflow(workflow)
      recheck_jobs = enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }
      expect(recheck_jobs).to be_present

      expect {
        described_class.resume_deferred_phase(workflow.id)
      }.to change { s1.runs.count }.by(1)

      expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
    end
  end

  describe ".advance_from" do
    # Graders of one fan-out finishing together queue on the workflow row to
    # dispatch the next step; the slowest waited past the lock timeout and
    # the error replaced the grader's real outcome.
    it "defers the next step through phase admission when its dispatch hits a lock conflict" do
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      allow(described_class).to receive(:create_run_and_enqueue).and_raise(ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded")
      freeze_time do
        # An already pending admission must not suppress the lock retry.
        WorkflowPhaseAdmissionJob.enqueue_once(workflow.id, s2.id)
        expect { described_class.advance_from(s1) }.to have_enqueued_job(WorkflowPhaseAdmissionJob)
          .with(workflow.id, s2.id).at(StepDispatcher::DISPATCH_LOCK_RETRY_DELAY.from_now)
      end
      expect(s2.reload).to be_queued
      expect(workflow.reload).to be_running
    end

    it "finishes the current step and then stops before the next step while manually paused" do
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      job.pause_manually!(by_user: job.user)

      expect {
        described_class.advance_from(s1)
      }.not_to change { s2.runs.count }

      expect(s2.reload).to be_queued
      expect(workflow.reload).to be_running
      expect(workflow.artifact("pause_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "phase_step_id" => s2.id,
        "phase_step_kind" => "summarize"
      )
    end

    it "finishes the current step and then pauses before the next step when provider usage is exhausted" do
      workflow.update!(state: "running", started_at: 1.minute.ago, agent_provider: "codex")
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      job.user.update!(
        provider_availability_pause_thresholds: { "codex" => 10 },
        codex_usage_status: "exhausted",
        codex_usage_observed_at: Time.current,
        codex_usage_snapshot: { "remaining_percent" => 0.0 }
      )
      allow(App::ProviderAvailability).to receive(:for_user).and_return(
        {
          provider: "codex",
          label: "Codex",
          state: "exhausted",
          usage_exhausted: true,
          retry_after: 1.hour.from_now.iso8601,
          message: "Codex usage limit has been reached.",
          usage: { remaining_percent: 0.0, observed_at: Time.current.iso8601 }
        }
      )

      expect {
        described_class.advance_from(s1)
      }.not_to change { s2.runs.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "reason" => "provider_usage_exhausted",
        "phase_step_id" => s2.id
      )
    end

    # Regression: a merge train's last grader failed while the provider was
    # below its low-usage threshold. The pause blocked the WorkUnit until the
    # usage reset a day later in front of grader_collect, which never calls an
    # agent, so the grade loop and the landing lane behind it stalled.
    it "dispatches a started workflow's non-agentic step while provider usage is exhausted" do
      unit = attach_work_unit(workflow, state: "running")
      workflow.update!(state: "running", started_at: 1.minute.ago, agent_provider: "codex")
      s1.update_columns(kind: "grader", state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
      s1.runs.create!(job: job, trigger_kind: "initial", state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
      s2.update_columns(kind: "grader_collect")
      allow(App::ProviderAvailability).to receive(:for_user).and_return(
        {
          provider: "codex",
          label: "Codex",
          state: "exhausted",
          usage_exhausted: true,
          retry_after: 1.day.from_now.iso8601,
          message: "Codex usage limit has been reached.",
          usage: { remaining_percent: 0.0, observed_at: Time.current.iso8601 }
        }
      )
      expect(ProviderAvailabilityPause.call(workflow: workflow)).to be_pause

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)

      expect(unit.reload).not_to be_blocked
      expect(workflow.reload.artifact("pause_reason")).to be_nil
    end

    # Regression: a started Codex workflow's next agentic step was held behind
    # a Codex low-usage pause for a day, although the owner's routing rules
    # send work to Claude while Codex is under 25% and Claude was available.
    # The step must run on the provider routing picks for it -- under phase
    # admission, and on a resume that skips it after the WorkUnit gate passed.
    context "when routing fails a started workflow's agentic step over to an available provider" do
      let(:owner) { job.owner_user || job.user }

      before do
        owner.update!(
          agent_provider: "codex",
          claude_oauth_token: "sk-ant-oat01-abc",
          codex_auth_mode: "api_key",
          codex_api_key: "sk-test",
          provider_availability_pause_thresholds: { "codex" => 10 }
        )
        [
          [ { usage: { provider: "codex", remaining_percent_less_than: 25 } }, %w[claude codex] ],
          [ {}, %w[codex claude] ]
        ].each_with_index do |(conditions, providers), index|
          ProviderRoutingRule.create!(
            scope_type: "user", scope_id: owner.id, position: index + 1,
            trigger: { type: "default" }, conditions: conditions,
            action: { type: "route", strategy: "fallback_order", candidates: providers.map { |provider| { provider: provider } } }
          )
        end
        workflow.update!(state: "running", started_at: 1.minute.ago, agent_provider: "codex")
        s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
        s1.runs.create!(job: job, trigger_kind: "initial", agent_provider: "codex", state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
        allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
        allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
        allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
          if provider == "codex"
            { provider: "codex", state: "available", usage: { remaining_percent: 7.0, observed_at: Time.current.iso8601 } }
          else
            { provider: provider, state: "available" }
          end
        end
      end

      it "runs the step on the routed provider and keeps the workflow's provider" do
        unit = attach_work_unit(workflow, state: "running")

        expect {
          described_class.advance_from(s1)
        }.to change { s2.runs.count }.by(1)

        expect(s2.runs.last.agent_provider).to eq("claude")
        expect(workflow.reload.agent_provider).to eq("codex")
        expect(workflow.artifact("pause_reason")).to be_nil
        expect(unit.reload).not_to be_blocked
      end

      it "routes the step on a resume that skips phase admission" do
        described_class.resume_deferred_phase(workflow.id, s2.id, check_phase_admission: false)

        expect(s2.runs.sole.agent_provider).to eq("claude")
      end

      it "still pauses the step under single-provider routing" do
        ProviderRoutingRule.where(scope_type: "user", scope_id: owner.id).delete_all
        ProviderRoutingRule.create!(
          scope_type: "user", scope_id: owner.id, position: 1,
          trigger: { type: "default" },
          action: { type: "route", strategy: "fallback_order", candidates: [ { provider: "codex" } ] }
        )

        expect {
          described_class.advance_from(s1)
        }.not_to change { s2.runs.count }

        expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PROVIDER_AVAILABILITY_BLOCK_REASON)
        expect(workflow.artifact("start_blocked_details")).to include("reason" => "provider_usage_low", "phase_step_id" => s2.id)
      end
    end

    it "uses an adversarial_review task-key override for that step without changing the workflow default" do
      allow(AgentProviders.for("claude")).to receive(:available_models).and_return([])
      allow(AgentProviders.for("codex")).to receive(:available_models).and_return([])
      s2.update!(kind: "adversarial_review")
      workflow.update!(state: "running", started_at: 1.minute.ago, agent_provider: "claude")
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      s1.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: "initial",
        candidates: [ { "provider" => "claude", "model" => "sonnet" } ]
      )
      ProviderRoutingRule.create!(
        scope_type: "repository",
        scope_id: job.repository_id,
        task_key: "adversarial_review",
        candidates: [ { "provider" => "codex", "model" => "gpt-5.1", "effort_level" => "high" } ]
      )

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)

      run = s2.runs.last
      expect(run.agent_provider).to eq("codex")
      expect(run.model).to eq("gpt-5.1")
      expect(run.effort_level).to eq("high")
      expect(workflow.reload.agent_provider).to eq("claude")
      expect(workflow.model).to be_nil
      expect(workflow.effort_level).to be_nil
    end

    it "resumes a manually paused workflow after unpause" do
      unit = attach_work_unit(workflow, state: "running")
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      JobManualPause.pause!(job, by_user: job.user)
      described_class.advance_from(s1)

      expect {
        JobManualPause.unpause!(job)
      }.to change { s2.runs.count }.by(1)

      expect(job.reload.manual_paused?).to be(false)
      expect(workflow.reload.artifact("pause_reason")).to be_nil
      expect(workflow.artifact("start_blocked_reason")).to be_nil
      expect(unit.reload).to have_attributes(
        state: "running",
        blocked_reason: nil,
        blocked_details: {}
      )
    end

    it "lets WorkUnit runtime gates block before creating the next Run" do
      unit = attach_work_unit(workflow, state: "running")
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      retry_at = 7.minutes.from_now
      gate_result = WorkUnits::GateResult.block(
        reason: WorkUnits::Gates::ProviderAvailability::REASON,
        retry_at: retry_at,
        details: {
          "provider" => "codex",
          "phase_step_id" => s2.id,
          "phase_step_kind" => s2.kind,
          "phase_step_position" => s2.position
        }
      )
      allow(WorkUnits::Scheduler).to receive(:evaluate!).and_call_original
      allow(WorkUnits::Scheduler).to receive(:evaluate!).with(unit, step: s2) do
        unit.block!(reason: gate_result.reason, blocked_until: gate_result.retry_at, details: gate_result.details)
        gate_result
      end

      expect {
        described_class.advance_from(s1)
      }.not_to change { s2.runs.count }

      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: "provider_availability"
      )
      expect(unit.blocked_details).to include(
        "provider" => "codex",
        "phase_step_id" => s2.id,
        "phase_step_kind" => "summarize"
      )
      expect(enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }.last[:at]).to be_within(2.seconds).of(retry_at.to_f)
    end

    it "records WorkUnit pause details when a pause request blocks the next Run" do
      unit = attach_work_unit(workflow, state: "running")
      unit.request_pause!
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.advance_from(s1)
      }.not_to change { s2.runs.count }

      expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
      expect(workflow.artifact("start_blocked_details")).to include(
        "phase_step_id" => s2.id,
        "phase_step_kind" => "summarize"
      )
      expect(unit.reload).to have_attributes(state: "blocked", blocked_reason: "manual_pause")
    end

    it "creates a Run on the next runnable step" do
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)
      expect(s3.runs.count).to eq(0)  # not yet
    end

    it "queues every ready immutable-source sibling under the distributed execution gates" do
      stub_grader_fanout_capacity!
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      enqueued_run_jobs_before = enqueued_jobs.count { |entry| entry[:job] == RunJob }

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)
        .and change { s3.runs.count }.by(1)

      expect(collect.runs.count).to eq(0)
      expect(enqueued_jobs.count { |entry| entry[:job] == RunJob } - enqueued_run_jobs_before).to eq(2)
    end

    it "creates exactly one collector Run when the final successful grader handoff repeats" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", state: "succeeded", depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", state: "succeeded", depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)

      expect {
        described_class.advance_from(s3)
        described_class.advance_from(s3)
      }.to change { collect.runs.count }.by(1)
    end

    it "queues mixed-capability immutable grader siblings independently and keeps collect blocked until both finish" do
      stub_grader_fanout_capacity!
      clear_live_worker_queues!
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(
        state: "running",
        started_at: 1.minute.ago,
        planned_execution_capabilities: { "os" => [ "macos" ] },
        planned_execution_source: "inferred",
        worker_storage_key: "storage-mac"
      )
      live_capable_worker_queue!(
        "runs",
        capabilities: { "os" => [ "linux" ] },
        hostname: "syrus-worker-linux"
      )
      live_capable_worker_queue!(
        "runs-macos-arm64",
        capabilities: { "os" => [ "macos" ] },
        hostname: "syrus-worker-mac"
      )
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(
        kind: "grader",
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        depends_on_ids: [ s1.id ],
        details: { "name" => "backend-tests", "required_capabilities" => { "os" => [ "linux" ] } }
      )
      s3.update!(
        kind: "grader",
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        depends_on_ids: [ s1.id ],
        details: { "name" => "ios-tests", "required_capabilities" => { "os" => [ "macos" ] } }
      )
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      clear_enqueued_jobs
      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)
        .and change { s3.runs.count }.by(1)

      expect(enqueued_jobs).to include(
        include("job_class" => "RunJob", "queue_name" => "runs"),
        include("job_class" => "RunJob", "queue_name" => "runs-macos-arm64")
      )
      expect(collect.runs.count).to eq(0)
    end

    it "continues past a blocked immutable sibling to enqueue unrelated ready siblings" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      blocked_on = Step.create!(
        workflow: workflow,
        kind: "grader",
        state: "running",
        position: 4,
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        depends_on_ids: [ s1.id ],
        started_at: 1.minute.ago
      )
      s2.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ blocked_on.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      collect.update!(next_step_id: blocked_on.id)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.advance_from(s1)
      }.to change { s3.runs.count }.by(1)

      expect(s2.runs.count).to eq(0)
      expect(collect.runs.count).to eq(0)
    end

    it "does not let per-step admission deferral block another ready immutable sibling" do
      stub_grader_fanout_capacity!
      enable_distributed_workflow_dag!(job.repository)
      AppSetting.current.update!(
        workflow_admission_policy: "phase_aware"
      )
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      deferred = WorkflowAdmissionBudget::Decision.new(
        action: "delay_until",
        reason: "predicted_budget_pressure_high",
        pressure: { "projected" => { "cpu_pressure" => 105.0 } },
        delay_until: 10.minutes.from_now,
        override: false,
        details: nil
      )
      admitted = WorkflowAdmissionBudget::Decision.new(
        action: "admit_now",
        reason: "within_budget",
        pressure: { "projected" => { "cpu_pressure" => 10.0 } },
        delay_until: nil,
        override: false,
        details: nil
      )
      allow(WorkflowAdmissionBudget).to receive(:call) do |workflow:, step: nil|
        step == s2 ? deferred : admitted
      end

      expect {
        described_class.advance_from(s1)
      }.to change { s3.runs.count }.by(1)

      expect(s2.runs.count).to eq(0)
      expect(collect.runs.count).to eq(0)
    end

    it "resumes a deferred immutable sibling without waiting for its linked-list predecessor" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(
        kind: "grader",
        state: "running",
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        depends_on_ids: [ s1.id ],
        started_at: 1.minute.ago
      )
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.resume_deferred_phase(workflow.id, s3.id, check_phase_admission: false)
      }.to change { s3.runs.count }.by(1)

      expect(s2.reload).to be_running
      expect(collect.runs.count).to eq(0)
    end

    it "dispatches parallel immutable siblings that cannot be consumed by the inline RunJob driver" do
      stub_grader_fanout_capacity!
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)
      current_run = s1.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      enqueued_run_jobs_before = enqueued_jobs.count { |entry| entry[:job] == RunJob }
      Thread.current[:syrus_current_run] = current_run

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)
        .and change { s3.runs.count }.by(1)

      expect(collect.runs.count).to eq(0)
      expect(enqueued_jobs.count { |entry| entry[:job] == RunJob } - enqueued_run_jobs_before).to eq(2)
    ensure
      Thread.current[:syrus_current_run] = nil
    end

    it "keeps pinned siblings serial even when their graph dependencies are ready together" do
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s2.update!(depends_on_ids: [ s1.id ])
      s3.update!(depends_on_ids: [ s1.id ])
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)

      expect(s3.runs.count).to eq(0)
    end

    it "keeps distributed-DAG-off workflows on the legacy first-successor walk despite explicit sibling edges" do
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s2.update_columns(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s3.update_columns(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)

      expect(s3.runs.count).to eq(0)
    end

    it "does not finish while a parallel sibling is still running" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", state: "succeeded", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ], started_at: 1.minute.ago, finished_at: Time.current)
      s3.update!(kind: "grader", state: "running", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ], started_at: 1.minute.ago)
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)

      expect {
        described_class.advance_from(s2)
      }.not_to change { collect.runs.count }

      expect(workflow.reload).to be_running
    end

    it "keeps collect steps blocked until all explicit dependencies are terminal" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      s2.update_columns(state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        placement_policy: Step::PlacementPolicy::CONTROL_PLANE,
        depends_on_ids: [ s2.id, s3.id ]
      )
      s3.update!(next_step_id: collect.id)

      expect {
        described_class.advance_from(s2)
      }.to change { collect.runs.count }.by(1)
    end

    # Regression: the reconciler reported a collector as a stranded handoff
    # every minute because its next_step predecessor (the first grader) had
    # succeeded while a sibling grader it depends on was still running.
    it "does not report a collector ready while a grader it depends on is running" do
      s1.update!(kind: "grader")
      s2.update!(kind: "grader")
      s3.update!(kind: "grader_collect", depends_on_ids: [ s1.id, s2.id ])
      s1.update!(next_step_id: s3.id)
      s2.update!(next_step_id: nil)
      s1.update_columns(state: "succeeded", finished_at: 1.minute.ago)
      s2.update_columns(state: "running", started_at: 2.minutes.ago)

      expect(described_class.deferred_phase_handoff_ready?(s3.reload)).to be(false)

      s2.update_columns(state: "failed", finished_at: Time.current)
      expect(described_class.deferred_phase_handoff_ready?(s3.reload)).to be(true)
    end

    it "requires every explicit dependency of a non-collector step to have completed" do
      s3.update!(depends_on_ids: [ s1.id, s2.id ])
      s2.update!(next_step_id: s3.id)
      s1.update_columns(state: "running", started_at: 2.minutes.ago)
      s2.update_columns(state: "succeeded", finished_at: 1.minute.ago)

      expect(described_class.deferred_phase_handoff_ready?(s3.reload)).to be(false)

      s1.update_columns(state: "succeeded", finished_at: Time.current)
      expect(described_class.deferred_phase_handoff_ready?(s3.reload)).to be(true)
    end

    # Regression: a review panel's fanout finished in a second, a later review
    # loop's template edge still pointed at that fanout, and the ready set
    # skipped the panel's not-yet-ready collect to start the later loop while
    # the first panel was still reviewing.
    it "never starts a later serial step past an earlier serial step that is not ready" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "adversarial_review", details: { "panel_fanout" => true })
      s2.update!(kind: "review_panel_collect", position: 2, details: { "panel_review_kind" => "adversarial_review" })
      s3.update!(kind: "security_review", position: 3, depends_on_ids: [ s1.id ])
      member = Step.create!(workflow: workflow, kind: "adversarial_review", position: 1,
        details: { "panel_member" => true }, next_step_id: s2.id)
      s1.update!(next_step_id: member.id)
      s2.update!(depends_on_ids: [ member.id ])
      s1.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      member.update_columns(state: "running", started_at: 1.minute.ago)

      expect { described_class.advance_from(s1) }.not_to change { Run.count }
      expect(s3.reload.runs).to be_empty
    end

    it "never starts a later serial step while an earlier serial step is running" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s3.update!(depends_on_ids: [ s1.id ])
      s1.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      s2.update_columns(state: "running", started_at: 1.minute.ago)

      expect { described_class.advance_from(s1) }.not_to change { s3.runs.count }
    end

    it "skips redundant nodes while finding the distributed ready set" do
      enable_distributed_workflow_dag!(job.repository)
      workflow.update!(state: "running", started_at: 1.minute.ago)
      s1.update!(kind: "grader_fanout", placement_policy: Step::PlacementPolicy::CONTROL_PLANE)
      s2.update!(kind: "test_plan", placement_policy: Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE, depends_on_ids: [ s1.id ])
      s3.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, depends_on_ids: [ s1.id ])
      workflow.set_artifact!("test_plan", { "steps" => [ "Run the tests" ], "notes" => nil })
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      expect {
        described_class.advance_from(s1)
      }.to change { s3.runs.count }.by(1)

      expect(s2.reload).to be_skipped
      expect(s2.details).to include("skip_reason" => "test_plan_already_submitted")
    end

    it "skips test_plan without creating a Run when the plan artifact already exists" do
      test_plan = Step.create!(workflow: workflow, kind: "test_plan", position: 2)
      s3.update!(position: 3)
      s2.update!(next_step_id: test_plan.id)
      test_plan.update!(next_step_id: s3.id)
      workflow.set_artifact!("test_plan", { "steps" => [ "Run the tests" ], "notes" => nil })

      expect {
        described_class.advance_from(s2)
      }.to change { s3.runs.count }.by(1)

      expect(test_plan.reload).to be_skipped
      expect(test_plan.runs.count).to eq(0)
      expect(test_plan.details).to include(
        "skipped" => true,
        "skip_reason" => "test_plan_already_submitted"
      )
    end

    it "skips cancelled steps and creates a Run on the first queued step beyond them" do
      Step.suppress_cancel_cascade do
        s2.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
      end
      expect {
        described_class.advance_from(s1)
      }.to change { s3.runs.count }.by(1)
      expect(s2.runs.count).to eq(0)
    end

    it "fails a PR-producing Workflow when no runnable step remains but no PR was published" do
      workflow.start!; workflow.save!
      Step.suppress_cancel_cascade do
        s2.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
        s3.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
      end
      described_class.advance_from(s1)
      expect(workflow.reload).to be_failed
      expect(workflow.failure_reason).to eq("pr_publication_missing_after_success")
      expect(workflow.artifact("failure_reason")).to eq("pr_publication_missing_after_success")
    end

    it "records cancelled step ids when a cancelled tail leaves no runnable work" do
      workflow.start!; workflow.save!
      s3.update!(kind: "format")
      Step.suppress_cancel_cascade do
        s2.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
        s3.update!(state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
      end

      described_class.advance_from(s1)

      expect(workflow.reload).to be_failed
      expect(workflow.failure_reason).to eq("no_runnable_steps_after_cancellation")
      expect(workflow.artifact("no_runnable_steps_after_cancellation"))
        .to eq("cancelled_step_ids" => [ s2.id, s3.id ])
    end

    it "transitions the Workflow to succeeded after the last step in the chain" do
      workflow.start!; workflow.save!
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      described_class.advance_from(s3)  # last step — no next
      expect(workflow.reload).to be_succeeded
    end

    it "clears a stale grader loop attention reason when the Workflow succeeds" do
      workflow.start!; workflow.save!
      job.update!(
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: 1.hour.ago
      )
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_succeeded
      expect(job.reload.needs_attention_reason).to be_nil
    end

    it "keeps unrelated attention reasons when the Workflow succeeds" do
      workflow.start!; workflow.save!
      job.update!(
        needs_attention: true,
        needs_attention_reason: Job::INVESTIGATION_ESCALATED_ATTENTION_REASON,
        needs_attention_since: 1.hour.ago
      )
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_succeeded
      expect(job.reload.needs_attention_reason).to eq(Job::INVESTIGATION_ESCALATED_ATTENTION_REASON)
    end

    it "fails instead of succeeding when a leaked tail reaches the end behind a dirty retry barrier" do
      workflow.start!; workflow.save!
      loop_id = SecureRandom.uuid
      grader_collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 1,
        loop_id: loop_id,
        iteration: 1,
        state: "failed",
        started_at: 3.minutes.ago,
        finished_at: 2.minutes.ago
      )
      s1.update!(next_step_id: grader_collect.id)
      grader_collect.update!(next_step_id: s2.id)
      s2.update!(position: 2)
      s3.update!(position: 3)
      s2.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_failed
      expect(workflow.failure_reason).to eq("uncleared_retry_until_barrier_after_success")
      expect(workflow.artifact("failure_reason")).to eq("uncleared_retry_until_barrier_after_success")
      expect(workflow.problem).to have_attributes(code: "uncleared_retry_until_barrier_after_success", provenance: "structured")
    end

    it "allows workflow success when the skipped retry barrier is marked retry_until_barrier_superseded" do
      workflow.start!; workflow.save!
      loop_id = SecureRandom.uuid
      grader_collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 1,
        loop_id: loop_id,
        iteration: 1,
        state: "skipped",
        details: {
          "skipped" => true,
          "skip_reason" => "preflight graders passed — main is already healthy",
          "retry_until_barrier_superseded" => true
        },
        started_at: 3.minutes.ago,
        finished_at: 2.minutes.ago
      )
      s1.update!(next_step_id: grader_collect.id)
      grader_collect.update!(next_step_id: s2.id)
      s2.update!(position: 2)
      s3.update!(position: 3)
      s2.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_succeeded
      expect(workflow.failure_reason).to be_nil
    end

    it "allows workflow success when a later retry barrier in the same loop succeeded" do
      workflow.start!; workflow.save!
      loop_id = SecureRandom.uuid
      old_collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 1,
        loop_id: loop_id,
        iteration: 1,
        state: "failed",
        started_at: 5.minutes.ago,
        finished_at: 4.minutes.ago
      )
      repair = Step.create!(
        workflow: workflow,
        kind: "implement",
        position: 2,
        loop_id: loop_id,
        iteration: 2,
        state: "succeeded",
        started_at: 4.minutes.ago,
        finished_at: 3.minutes.ago
      )
      latest_collect = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        loop_id: loop_id,
        iteration: 2,
        state: "succeeded",
        started_at: 3.minutes.ago,
        finished_at: 2.minutes.ago
      )
      s1.update!(next_step_id: old_collect.id)
      old_collect.update!(next_step_id: repair.id)
      repair.update!(next_step_id: latest_collect.id)
      latest_collect.update!(next_step_id: s2.id)
      s2.update!(position: 4)
      s3.update!(position: 5)
      s2.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_succeeded
    end

    it "does not finish the Workflow while another descendant Step or Run is still active" do
      workflow.start!
      workflow.save!
      s1.update_columns(state: "running", started_at: 1.minute.ago)
      run = s1.runs.create!(job: job, trigger_kind: "initial")
      run.update_columns(state: "running", started_at: 1.minute.ago, last_heartbeat_at: Time.current)
      s3.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      allow(WorkflowWorkspace).to receive(:cleanup_for)

      described_class.advance_from(s3)

      expect(workflow.reload).to be_running
      expect(WorkflowWorkspace).not_to have_received(:cleanup_for)
    end

    it "schedules a merge-state poll after a pending stacked auto-merge rebase push" do
      clear_enqueued_jobs
      job.repository.update!(auto_merge_enabled: true)
      job.update!(pr_number: 42, branch_name: "syrus/issue-42-#{job.id}")
      pending = Workflows::AutoMerge.instantiate(job: job)
      pending.set_artifact!("pending_auto_merge", "waiting_for_parent")
      pending.cancel!
      pending.save!
      rebase = Workflow.create!(job: job, trigger_kind: "rebase")
      force_push = Step.create!(workflow: rebase, kind: "force_push", position: 0)
      rebase.start!; rebase.save!
      force_push.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(force_push)

      expect(enqueued_jobs.any? { |entry| entry[:job] == PollMergeStateJob }).to be(true)
    end

    it "cascades stack child rebases after a force-push workflow succeeds" do
      clear_enqueued_jobs
      job.update!(state: "implemented", pr_number: 42, branch_name: "syrus/issue-42-#{job.id}")
      child = Factories.job_record(repository: job.repository, issue_number: 43, state: "implemented").tap do |child_job|
        JobDependency.create!(job: child_job, depends_on_job: job, source: "manual")
        child_job.update!(
          parent_job: job,
          branch_name: "syrus/issue-43-#{child_job.id}",
          pr_number: 43
        )
      end
      rebase = Workflow.create!(job: job, trigger_kind: "rebase")
      force_push = Step.create!(workflow: rebase, kind: "force_push", position: 0)
      rebase.start!
      rebase.save!
      force_push.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      Run.create!(job: job, step: force_push, trigger_kind: "rebase", agent_provider: "claude", state: "succeeded", head_sha: "parent-head")

      expect {
        described_class.advance_from(force_push)
      }.to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)

      child_rebase = child.workflows.where(trigger_kind: "stack_rebase").last
      expect(child_rebase.artifact("rebase_base_branch")).to eq(job.branch_name)
      expect(child_rebase.runs.where(state: "queued").count).to eq(1)
    end

    it "cascades stack child rebases after a recovered push workflow succeeds" do
      clear_enqueued_jobs
      job.update!(state: "implemented", pr_number: 42, branch_name: "syrus/issue-42-#{job.id}")
      child = Factories.job_record(repository: job.repository, issue_number: 43, state: "implemented").tap do |child_job|
        JobDependency.create!(job: child_job, depends_on_job: job, source: "manual")
        child_job.update!(
          parent_job: job,
          branch_name: "syrus/issue-43-#{child_job.id}",
          pr_number: 43
        )
      end
      follow_up = Workflow.create!(job: job, trigger_kind: "pr_comment")
      push_after_rebase = Step.create!(workflow: follow_up, kind: "push_after_rebase", position: 0)
      follow_up.start!
      follow_up.save!
      push_after_rebase.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      Run.create!(job: job, step: push_after_rebase, trigger_kind: "pr_comment", agent_provider: "claude", state: "succeeded", head_sha: "parent-head")

      expect {
        described_class.advance_from(push_after_rebase)
      }.to change { child.reload.workflows.where(trigger_kind: "stack_rebase").count }.by(1)

      child_rebase = child.workflows.where(trigger_kind: "stack_rebase").last
      expect(child_rebase.artifact("rebase_base_branch")).to eq(job.branch_name)
      expect(child_rebase.runs.where(state: "queued").count).to eq(1)
    end

    it "advances a succeeded grade step to the post-loop step" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      grade = loop_wf.steps.find_by!(kind: "grade", iteration: 1)
      summarize = loop_wf.steps.find_by!(kind: "summarize")
      # The barrier has to actually be succeeded, as the example name says.
      # A post-loop step no longer advances past a retry_until barrier that has
      # not cleanly succeeded (StepDispatcher#blocked_by_uncleared_retry_until_barrier?),
      # which is the invariant "Guard workflow success on clean retry barriers"
      # introduced. update_columns so the succeed! callback does not advance the
      # chain before the assertion does.
      grade.update_columns(state: "succeeded", finished_at: Time.current)

      expect {
        described_class.advance_from(grade)
      }.to change { summarize.runs.count }.by(1)
    end

    it "keeps workflows without loops on the existing linear path" do
      s1.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      expect {
        described_class.advance_from(s1)
      }.to change { s2.runs.count }.by(1)

      expect(workflow.steps.where.not(loop_id: nil)).to be_empty
      expect(workflow.reload).to be_queued
    end
  end

  describe ".fail_from" do
    # Regression: `grader_fanout` has no fail_policy, so `fail!` fell through to
    # hard_fail_workflow! no matter how the run was classified. A deploy
    # restarting a worker mid-fanout therefore killed whole merge trains, even
    # though the run was already recorded as retryable infrastructure.
    def failed_fanout_with(classification:, retryable:)
      wf = workflow_with_grader_retry_until(max_iterations: 3)
      fanout = wf.steps.find_by!(kind: "grader_fanout", iteration: 1)
      run = fanout.runs.create!(job: job, trigger_kind: "manual")
      run.update_column(:state, "failed")
      RunFailureClassification.create!(
        run: run,
        classification: classification,
        retryable: retryable,
        classified_at: Time.current
      )
      fanout.update_column(:state, "failed")
      [ wf, fanout ]
    end

    it "retries a hard-failing step whose run died of infrastructure" do
      wf, fanout = failed_fanout_with(classification: "worker_died", retryable: true)

      expect { described_class.fail_from(fanout) }.to change { fanout.reload.runs.count }.by(1)

      expect(fanout.reload.state).to eq("queued")
      expect(wf.reload.state).not_to eq("failed")
    end

    # Production: a four-minute provider outage failed a main-branch repair's
    # implement step three times in a row, because each rerun started at once.
    it "waits out a backoff before rerunning a step that hit a transient provider error" do
      wf, fanout = failed_fanout_with(classification: "provider_transient", retryable: true)

      freeze_time do
        expect { described_class.fail_from(fanout) }.not_to change { fanout.reload.runs.count }

        expect(fanout.reload.state).to eq("queued")
        expect(fanout.details[StepDispatcher::RETRY_NOT_BEFORE_DETAIL]).to eq(1.minute.from_now.iso8601)
        expect(wf.reload.state).not_to eq("failed")
        expect(WorkflowPhaseAdmissionJob).to have_been_enqueued.with(wf.id, fanout.id).at(1.minute.from_now)
      end
    end

    it "still hard-fails when the run was not retryable" do
      wf, fanout = failed_fanout_with(classification: "grader_failure", retryable: false)

      described_class.fail_from(fanout)

      expect(fanout.reload.state).to eq("failed")
      expect(wf.reload.state).to eq("failed")
    end

    it "stops retrying an infrastructure failure once the budget is spent" do
      wf, fanout = failed_fanout_with(classification: "worker_died", retryable: true)
      extra = StepDispatcher::INFRASTRUCTURE_STEP_RETRY_LIMIT
      extra.times do
        r = fanout.runs.create!(job: job, trigger_kind: "manual")
        r.update_column(:state, "failed")
      end
      fanout.update_column(:state, "failed")

      described_class.fail_from(fanout.reload)

      expect(wf.reload.state).to eq("failed")
    end

    # Regression: a deterministic timeout was rerun in place up to the full
    # infrastructure budget on every workflow attempt. A rerun that fails
    # exactly like the run before it now fails the workflow, so the next
    # remediation is a fresh workflow on the shared Runs::RepeatedFailure
    # budget rather than another identical rerun.
    it "stops rerunning in place once a rerun repeated the same failure" do
      wf, fanout = failed_fanout_with(classification: "timeout", retryable: true)
      first = fanout.runs.sole
      RunDiagnostic.create!(run: first, error_class: "Timeout::Error", error_message: "execution expired")

      expect { described_class.fail_from(fanout) }.to change { fanout.reload.runs.count }.by(1)

      rerun = fanout.runs.reorder(:id).last
      rerun.update_column(:state, "failed")
      RunDiagnostic.create!(run: rerun, error_class: "Timeout::Error", error_message: "execution expired")
      RunFailureClassification.find_or_initialize_by(run_id: rerun.id)
        .update!(classification: "timeout", retryable: true, classified_at: Time.current)
      fanout.update_column(:state, "failed")

      expect { described_class.fail_from(fanout.reload) }.not_to change { fanout.reload.runs.count }
      expect(wf.reload.state).to eq("failed")
    end

    it "materializes the next loop iteration when grade fails with budget remaining" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      implement = loop_wf.steps.find_by!(kind: "implement", iteration: 1)
      grade = loop_wf.steps.find_by!(kind: "grade", iteration: 1)
      summarize = loop_wf.steps.find_by!(kind: "summarize")
      run = implement.runs.create!(job: job, trigger_kind: "manual")
      ProviderSession.create!(run: run, session_id: "S-iter-1", transcript_jsonl: "{}\n")
      implement.update_column(:state, "succeeded")

      expect {
        described_class.fail_from(grade)
      }.to change { loop_wf.steps.count }.by(2)
       .and change { Run.count }.by(1)

      new_steps = loop_wf.reload.steps.where(loop_id: grade.loop_id, iteration: 2).order(:position).to_a
      expect(new_steps.map(&:kind)).to eq(%w[ implement grade ])
      expect(grade.reload.next_step).to eq(new_steps.first)
      expect(new_steps.first.next_step).to eq(new_steps.last)
      expect(new_steps.last.next_step).to eq(summarize)
      expect(new_steps.first.runs.last.parent_session_id).to eq("S-iter-1")
      expect(new_steps.first.runs.last.iteration).to eq(2)
    end

    it "materializes exactly one loop iteration when failure propagation races" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      grade = loop_wf.steps.find_by!(kind: "grade", iteration: 1)
      lock_attempts = Set.new
      guard_entries = Set.new
      guard_completions = Set.new
      mutex = Mutex.new
      condition = ConditionVariable.new
      # Avoid serializing the contenders on an unrelated SQLite activity write.
      allow(WorkflowActivity).to receive(:record!).and_call_original
      decisions = Queue.new
      proceed = Queue.new
      allow(WorkflowActivity).to receive(:record!).with(hash_including(event_type: "grader_loop_decision")) do
        decisions << true
        proceed.pop
      end
      # The Workflow row lock is taken through its ancestry (NY40, Lineage).
      allow(Lineage).to receive(:lock!).and_wrap_original do |original, record|
        if record.is_a?(Workflow)
          mutex.synchronize do
            lock_attempts << Thread.current.object_id
            condition.broadcast
          end
        end
        original.call(record)
      end
      allow_any_instance_of(described_class)
        .to receive(:next_loop_iteration_already_materialized?)
        .and_wrap_original do |original, *args|
          actor = Thread.current.object_id
          mutex.synchronize do
            guard_entries << actor
            wait_for_concurrent_dispatcher!(condition, mutex) do
              guard_entries.size >= 2 || lock_attempts.size >= 2
            end
          end

          result = original.call(*args)

          mutex.synchronize do
            guard_completions << actor
            condition.broadcast
            # Without the production lock, hold both callers after the guard
            # until both observed the old continuation. This deterministically
            # reproduces the check-then-act race the row lock prevents.
            if lock_attempts.empty?
              wait_for_concurrent_dispatcher!(condition, mutex) { guard_completions.size >= 2 }
            end
          end
          result
        end

      errors = Queue.new
      threads = 2.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            competing_grade = Step.find(grade.id)
            described_class.fail_from(competing_grade)
          rescue StandardError => error
            errors << error
          end
        end
      end
      2.times { raise "Competing dispatcher never reached the loop decision" unless decisions.pop(timeout: 60) }
      proceed.close
      threads.each { |thread| thread.join(60) || raise("concurrent fail_from timed out") }
      raise errors.pop unless errors.empty?

      iteration_steps = loop_wf.steps.where(loop_id: grade.loop_id, iteration: 2).order(:position)
      expect(iteration_steps.pluck(:kind)).to eq(%w[ implement grade ])
      expect(iteration_steps.sum { |step| step.runs.count }).to eq(1)
    ensure
      proceed&.close
      threads&.each { |thread| thread.kill.join }
    end

    def wait_for_concurrent_dispatcher!(condition, mutex)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 60
      until yield
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise "concurrent fail_from coordination timed out" unless remaining.positive?

        condition.wait(mutex, remaining)
      end
    end

    it "spends the loop budget before failing the workflow after repeated grade failures" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      loop_wf.start!; loop_wf.save!

      described_class.fail_from(loop_wf.steps.find_by!(kind: "grade", iteration: 1))
      expect(loop_wf.reload).to be_running
      expect(loop_wf.failure_count).to eq(0)
      expect(loop_wf.steps.where(kind: "implement").pluck(:iteration)).to eq([ 1, 2 ])

      described_class.fail_from(loop_wf.steps.find_by!(kind: "grade", iteration: 2))
      expect(loop_wf.reload).to be_running
      expect(loop_wf.failure_count).to eq(0)
      expect(loop_wf.steps.where(kind: "implement").pluck(:iteration)).to eq([ 1, 2, 3 ])

      described_class.fail_from(loop_wf.steps.find_by!(kind: "grade", iteration: 3))
      expect(loop_wf.reload).to be_failed
      expect(loop_wf.failure_reason).to eq("loop_exhausted_after_grader_failure")
      expect(loop_wf.failure_count).to eq(1)
    end

    it "records the grader loop decision when no template loop node matches" do
      loop_wf = Workflow.create!(
        job: job,
        trigger_kind: "manual",
        chain_template: [
          { "type" => "loop", "max_iterations" => 2, "steps" => %w[ implement adversarial_review ] }
        ]
      )
      grade = Step.create!(workflow: loop_wf, kind: "grade", position: 0, iteration: 1, loop_id: "loop-a")

      WorkflowActivity.synchronously do
        described_class.fail_from(grade)
      end

      event = grader_loop_decision_for(grade)
      expect(event.reason_key).to eq("grader_loop_no_matching_node")
      expect(event.metadata).to include(
        "outcome" => "grader_loop_no_matching_node",
        "loop_id" => "loop-a",
        "iteration" => 1,
        "loop_node_matched" => false,
        "actual_step_kinds" => %w[ grade ],
        "comparable_step_kinds" => %w[ grade ]
      )
      expect(event.metadata.fetch("candidate_expected_step_kinds")).to contain_exactly(
        include(
          "type" => "loop",
          "expected_step_kinds" => contain_exactly(%w[ implement adversarial_review ], %w[ adversarial_review ], %w[ implement ]),
          "max_iterations" => 2
        )
      )
      expect(loop_wf.reload).to be_failed
    end

    it "fails the workflow and cancels post-loop steps when grade exhausts the loop budget" do
      loop_wf = workflow_with_loop(max_iterations: 1)
      loop_wf.start!; loop_wf.save!
      grade = loop_wf.steps.find_by!(kind: "grade", iteration: 1)
      summarize = loop_wf.steps.find_by!(kind: "summarize")
      pr_open = loop_wf.steps.find_by!(kind: "pr_open")

      WorkflowActivity.synchronously do
        described_class.fail_from(grade)
      end

      expect(loop_wf.reload).to be_failed
      expect(loop_wf.failure_reason).to eq("loop_exhausted_after_grader_failure")
      expect(loop_wf.failure_count).to eq(1)
      expect(summarize.reload).to be_cancelled
      expect(summarize.cancellation_reason).to eq("loop_exhausted_after_grader_failure")
      expect(pr_open.reload).to be_cancelled
      expect(pr_open.cancellation_reason).to eq("loop_exhausted_after_grader_failure")
      expect(grader_loop_decision_for(grade)).to have_attributes(
        reason_key: "grader_loop_budget_exhausted",
        metadata: include(
          "outcome" => "grader_loop_budget_exhausted",
          "loop_id" => "loop-a",
          "iteration" => 1,
          "max_iterations" => 1,
          "loop_node_matched" => true,
          "actual_step_kinds" => %w[ implement grade ],
          "comparable_step_kinds" => %w[ implement grade ],
          "matched_node" => include("expected_step_kinds" => include(%w[ implement grade ]))
        )
      )
    end

    it "hard-fails the workflow when a non-grade step inside a loop fails" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      loop_wf.start!; loop_wf.save!
      implement = loop_wf.steps.find_by!(kind: "implement", iteration: 1)

      expect {
        described_class.fail_from(implement)
      }.not_to change { loop_wf.steps.count }

      expect(loop_wf.reload).to be_failed
      expect(loop_wf.failure_reason).to be_nil
    end
  end

  describe ".fail_from" do
    it "inserts the next loop iteration before continuation steps" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::Loop.new(max_iterations: 2, steps: [ :implement, :grade ]),
              :summarize,
              :pr_open

        def self.trigger_kind = "initial"
      end
      loop_workflow = workflow_class.instantiate(job: job)
      grade, summarize, pr_open = loop_workflow.steps.order(:position)

      expect {
        described_class.fail_from(grade)
      }.to change { Run.count }.by(1)

      loop_id = grade.loop_id
      expect(loop_workflow.steps.order(:position).pluck(:kind, :position, :iteration, :loop_id)).to eq([
        [ "grade", 0, 1, loop_id ],
        [ "implement", 1, 2, loop_id ],
        [ "grade", 2, 2, loop_id ],
        [ "summarize", 3, 1, nil ],
        [ "pr_open", 4, 1, nil ]
      ])
      expect(grade.reload.next_step).to eq(loop_workflow.steps.find_by!(kind: "implement", iteration: 2))
      expect(loop_workflow.steps.find_by!(kind: "grade", iteration: 2).next_step).to eq(summarize)
      expect(pr_open.reload.position).to eq(4)
    end

    it "inserts retry_until repair steps only after a failed check-only first iteration" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 2,
                repair_first: false,
                repair: [ :landing_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :push,
              :auto_merge

        def self.trigger_kind = "auto_merge"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      grader_fanout, grader_collect, push, auto_merge = retry_workflow.steps.order(:position)

      expect {
        described_class.fail_from(grader_collect)
      }.to change { Run.count }.by(1)

      loop_id = grader_fanout.loop_id
      expect(retry_workflow.steps.order(:position).pluck(:kind, :position, :iteration, :loop_id)).to eq([
        [ "grader_fanout", 0, 1, loop_id ],
        [ "grader_collect", 1, 1, loop_id ],
        [ "landing_fix", 2, 2, loop_id ],
        [ "grader_fanout", 3, 2, loop_id ],
        [ "grader_collect", 4, 2, loop_id ],
        [ "push", 5, 1, nil ],
        [ "auto_merge", 6, 1, nil ]
      ])
      expect(grader_collect.reload.next_step).to eq(retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 2))
      expect(retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2).next_step).to eq(push)
      expect(auto_merge.reload.position).to eq(6)
    end

    # Regression: deciding the next loop iteration selected the iteration's
    # whole steps rows -- every grader's output in `details` -- with ORDER BY
    # position, which no index serves once loop_id and iteration are in the
    # WHERE. MySQL raised `Out of sort memory`, the decision never ran, and a
    # merge train landed nothing without ever starting its landing_fix.
    it "decides the landing repair without sorting whole step rows" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 2,
                repair_first: false,
                repair: [ :landing_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :push

        def self.trigger_kind = "auto_merge"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      _grader_fanout, grader_collect = retry_workflow.steps.order(:position)

      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        statements << [ payload[:sql], caller.grep(%r{/app/(services|models)/}).first(3) ]
      end
      begin
        described_class.fail_from(grader_collect)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(retry_workflow.steps.where(kind: "landing_fix", iteration: 2)).to exist
      whole_row_step_sorts = statements.select do |sql, _frames|
        sql.match?(/select\s+[`"]?steps[`"]?\.\*/i) && sql.match?(/\border by\b/i) && sql.match?(/[`"]?loop_id[`"]?\s*=/i)
      end
      expect(whole_row_step_sorts).to be_empty, whole_row_step_sorts.map { |sql, frames| "#{sql}\n  #{frames.join("\n  ")}" }.join("\n")
    end

    it "leaves a step queued when its readiness check raises" do
      workflow_class = Class.new(Workflows::Base) do
        steps :prepare, :push

        def self.trigger_kind = "auto_merge"
      end
      ready_workflow = workflow_class.instantiate(job: job)
      prepare, push = ready_workflow.steps.order(:position)
      prepare.update_columns(state: "succeeded")
      allow_any_instance_of(Step).to receive(:dependencies_settled?).and_wrap_original do |original, **options|
        raise ActiveRecord::StatementInvalid if original.receiver == push

        original.call(**options)
      end

      described_class.advance_from(prepare)

      expect(push.reload).to be_queued
      expect(push.runs).to be_empty
    end

    it "skips the repair step and regrades directly when grader_collect only saw transient/infrastructure grader failures" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 2,
                repair_first: false,
                repair: [ :landing_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :push,
              :auto_merge

        def self.trigger_kind = "auto_merge"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      grader_fanout, grader_collect, push, auto_merge = retry_workflow.steps.order(:position)
      grader_collect.update!(
        details: grader_collect.details.to_h.merge(
          Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true
        )
      )

      expect {
        described_class.fail_from(grader_collect)
      }.to change { Run.count }.by(1)

      loop_id = grader_fanout.loop_id
      expect(retry_workflow.steps.order(:position).pluck(:kind, :position, :iteration, :loop_id)).to eq([
        [ "grader_fanout", 0, 1, loop_id ],
        [ "grader_collect", 1, 1, loop_id ],
        [ "grader_fanout", 2, 2, loop_id ],
        [ "grader_collect", 3, 2, loop_id ],
        [ "push", 4, 1, nil ],
        [ "auto_merge", 5, 1, nil ]
      ])
      expect(retry_workflow.steps.find_by(kind: "landing_fix")).to be_nil
      expect(grader_collect.reload.next_step).to eq(retry_workflow.steps.find_by!(kind: "grader_fanout", iteration: 2))
      expect(retry_workflow.reload.artifact("transient_grader_repair_skips")).to contain_exactly(
        include("iteration" => 1)
      )
    end

    it "terminates visibly after bounded check-only retries for persistent worker loss" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      first_collect.update!(details: {
        Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true,
        "failure_code" => "worker_died"
      })

      described_class.fail_from(first_collect)

      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      second_collect.update!(details: {
        Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true,
        "failure_code" => "worker_died"
      })
      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.failure_reason).to eq("landing_repair_flaky_retry_exhausted")
      expect(retry_workflow.steps.where(kind: "landing_fix")).to be_empty
      expect(retry_workflow.steps.where(kind: "grader_collect").pluck(:iteration)).to contain_exactly(1, 2)
      expect(retry_workflow.artifact("transient_grader_repair_skips")).to contain_exactly(
        include("iteration" => 1)
      )
      expect(retry_workflow.artifact(LandingRepairOutcome::SUMMARY_ARTIFACT_KEY)).to include(
        "reason" => "landing_repair_flaky_retry_exhausted",
        "flaky_retries" => 2,
        "flaky_retry_limit" => LandingRepairOutcome::FLAKY_RETRY_LIMIT
      )
    end

    it "applies placement metadata to dynamically inserted retry_until iterations when distributed workflows are enabled" do
      Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 2,
                repair_first: false,
                repair: [ :landing_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :push

        def self.trigger_kind = "auto_merge"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      grader_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)

      described_class.fail_from(grader_collect)

      expect(retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 2).placement_policy).to eq(
        Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
      )
      expect(retry_workflow.steps.find_by!(kind: "grader_fanout", iteration: 2).placement_policy).to eq(
        Step::PlacementPolicy::CONTROL_PLANE
      )
      expect(retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2).placement_policy).to eq(
        Step::PlacementPolicy::CONTROL_PLANE
      )
    end

    it "advances retry_until check-only first iteration without materializing repair when checks pass" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 2,
                repair_first: false,
                repair: [ :landing_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :push

        def self.trigger_kind = "auto_merge"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      grader_collect = retry_workflow.steps.find_by!(kind: "grader_collect")
      push = retry_workflow.steps.find_by!(kind: "push")
      original_step_count = retry_workflow.steps.count
      # "when checks pass" means the barrier succeeded; `push` no longer
      # advances past an uncleared retry_until barrier. See the note on the
      # grade-step example above.
      grader_collect.update_columns(state: "succeeded", finished_at: Time.current)

      expect {
        described_class.advance_from(grader_collect)
      }.to change { push.runs.count }.by(1)

      expect(retry_workflow.steps.count).to eq(original_step_count)
      expect(push.runs.last.iteration).to eq(1)
      expect(retry_workflow.steps.find_by(kind: "landing_fix")).to be_nil
    end

    it "exits a ci_failure retry_until loop after a repeated no-op main-branch diagnosis" do
      workflow_class = Class.new(Workflows::Base) do
        steps Workflows::RetryUntil.new(
                max_iterations: 3,
                repair: [ :analyze_and_fix ],
                check: [ :grader_fanout, :grader_collect ]
              ),
              :summarize_amend,
              :push

        def self.trigger_kind = "ci_failure"
      end
      retry_workflow = workflow_class.instantiate(job: job)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      described_class.fail_from(first_collect)
      second_analyze = retry_workflow.steps.find_by!(kind: "analyze_and_fix", iteration: 2)
      second_fanout = retry_workflow.steps.find_by!(kind: "grader_fanout", iteration: 2)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      summarize = retry_workflow.steps.find_by!(kind: "summarize_amend")
      second_run = second_analyze.runs.last
      second_run.update!(state: "succeeded", step_agent_diff: "", agent_diff: "diff --git a/fix.rb b/fix.rb\n+ok")
      second_analyze.update_columns(state: "succeeded")
      retry_workflow.set_artifact!(
        CiRepair::NonActionableDiagnosis::ARTIFACT_KEY,
        {
          "outcome" => CiRepair::NonActionableDiagnosis::OUTCOME,
          "run_id" => second_run.id,
          "step_id" => second_analyze.id,
          "iteration" => 2,
          "observed_sha" => "base123",
          "failing_tests" => [ "rspec-ci" ],
          "reason" => "same failure on origin/main"
        }
      )

      expect {
        described_class.advance_from(second_analyze)
      }.to change { summarize.reload.runs.count }.by(1)

      expect(second_fanout.reload).to be_skipped
      expect(second_collect.reload).to be_skipped
      expect(second_fanout.details).to include("skip_reason" => "blocked_by_main")
      expect(retry_workflow.reload.artifact(CiRepair::NonActionableDiagnosis::ARTIFACT_KEY)).to include(
        "outcome" => "blocked_by_main",
        "skipped_check_step_ids" => contain_exactly(second_fanout.id, second_collect.id)
      )
      expect(summarize.runs.last.iteration).to eq(1)
    end

    it "stops a retry_until grader loop when the failing set is unchanged between rounds" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      WorkflowActivity.synchronously do
        expect {
          described_class.fail_from(second_collect)
        }.not_to change { retry_workflow.steps.count }
      end

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.failure_reason).to eq("grader_loop_no_progress")
      expect(job.reload.needs_attention_reason).to eq("grader_loop_no_progress")
      stop = retry_workflow.artifact("grader_loop_stop")
      expect(stop).to include(
        "reason" => "grader_loop_no_progress",
        "failing_set" => contain_exactly("spec/a_spec.rb", "spec/b_spec.rb")
      )
      expect(stop.fetch("rounds").map { |round| round.fetch("grader_results").first.fetch("failed_tests").map { |test| test.fetch("identity") } }).to eq([
        %w[spec/a_spec.rb spec/b_spec.rb],
        %w[spec/a_spec.rb spec/b_spec.rb]
      ])
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_nil
      expect(grader_loop_decision_for(second_collect)).to have_attributes(
        reason_key: "grader_loop_no_progress",
        metadata: include(
          "outcome" => "grader_loop_no_progress",
          "loop_id" => "grade-loop",
          "iteration" => 2,
          "max_iterations" => 3,
          "loop_node_matched" => true,
          "actual_step_kinds" => %w[ landing_fix grader_fanout grader grader_collect ],
          "comparable_step_kinds" => %w[ landing_fix grader_fanout grader_collect ],
          "progress" => include(
            "verdict" => "stop",
            "stop" => true,
            "payload" => include("reason" => "grader_loop_no_progress")
          )
        )
      )
    end

    it "does not charge an inconclusive landing no-op to the repair budget and regrades immediately" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/pr_lookup_spec.rb])
      described_class.fail_from(first_collect)

      landing_fix = retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 2)
      LandingRepairOutcome.record!(
        step: landing_fix,
        outcome: "inconclusive_no_op",
        evidence: {
          "repair_head_sha" => "unchanged-head",
          "failing_context" => [ { "grader" => "rspec", "command" => "bin/rspec" } ]
        }
      )
      retry_workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "unchanged-head")
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/pr_lookup_spec.rb])

      WorkflowActivity.synchronously do
        expect { described_class.fail_from(second_collect) }.to change { Run.count }.by(1)
      end

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 3)).to be_present
      expect(grader_loop_decision_for(second_collect).metadata.fetch("landing_repair")).to include(
        "repair_iterations" => 0,
        "no_progress_attempts" => 1
      )
    end

    it "terminates a landing loop deterministically after repeated inconclusive no-op turns" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/pr_lookup_spec.rb])
      described_class.fail_from(first_collect)

      (2..3).each do |iteration|
        landing_fix = retry_workflow.steps.find_by!(kind: "landing_fix", iteration: iteration)
        LandingRepairOutcome.record!(step: landing_fix, outcome: "inconclusive_no_op")
        collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: iteration)
        add_failed_grader!(retry_workflow, collect, failed_tests: %w[spec/pr_lookup_spec.rb])
        described_class.fail_from(collect)
      end

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.failure_reason).to eq("landing_repair_no_progress_exhausted")
      expect(retry_workflow.artifact("landing_repair_summary")).to include(
        "repair_iterations" => 0,
        "no_progress_attempts" => 2,
        "no_progress_limit" => 2,
        "reason" => "landing_repair_no_progress_exhausted"
      )
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 4)).to be_nil
    end

    it "upgrades a clean-tree turn when the equivalent full grader rerun succeeds" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/pr_lookup_spec.rb])
      described_class.fail_from(first_collect)

      landing_fix = retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 2)
      LandingRepairOutcome.record!(
        step: landing_fix,
        outcome: "inconclusive_no_op",
        evidence: {
          "repair_head_sha" => "unchanged-head",
          "failing_context" => [ { "grader" => "rspec", "command" => "bin/rspec" } ]
        }
      )
      retry_workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "unchanged-head")
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      successful_grader = Step.create!(
        workflow: retry_workflow,
        kind: "grader",
        position: second_collect.position,
        iteration: 2,
        loop_id: second_collect.loop_id,
        state: "succeeded",
        details: { "name" => "rspec", "command" => "bin/rspec" }
      )
      successful_grader.runs.create!(
        job: job,
        trigger_kind: retry_workflow.trigger_kind,
        state: "succeeded",
        iteration: 2
      )
      second_collect.update_columns(state: "succeeded", finished_at: Time.current)

      described_class.advance_from(second_collect)

      outcome = retry_workflow.reload.artifact("landing_repair_outcomes").last
      expect(outcome).to include("outcome" => "verified_no_change_resolution")
      expect(outcome.dig("evidence", "successful_equivalent_rerun")).to contain_exactly(
        include("grader" => "rspec", "command" => "bin/rspec", "state" => "succeeded")
      )
      expect(outcome.dig("evidence", "rerun_head_sha")).to eq("unchanged-head")
      expect(outcome.dig("evidence", "failing_context")).to contain_exactly(
        include("grader" => "rspec", "command" => "bin/rspec")
      )
    end

    it "does not verify an older no-op after an intervening committed repair changes the landing head" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      old_fix = Step.create!(
        workflow: retry_workflow,
        kind: "landing_fix",
        position: 20,
        iteration: 2,
        loop_id: "grade-loop"
      )
      LandingRepairOutcome.record!(
        step: old_fix,
        outcome: "inconclusive_no_op",
        evidence: {
          "repair_head_sha" => "head-before-repair",
          "failing_context" => [ { "grader" => "rspec", "command" => "bin/rspec" } ]
        }
      )
      committed_fix = Step.create!(
        workflow: retry_workflow,
        kind: "landing_fix",
        position: 21,
        iteration: 3,
        loop_id: "grade-loop"
      )
      LandingRepairOutcome.record!(
        step: committed_fix,
        outcome: "committed_repair",
        evidence: { "head_sha" => "head-after-repair" }
      )
      collect = Step.create!(
        workflow: retry_workflow,
        kind: "grader_collect",
        position: 22,
        iteration: 3,
        loop_id: "grade-loop",
        state: "succeeded"
      )
      retry_workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "head-after-repair")

      LandingRepairOutcome.verify_latest_no_change!(collect)

      expect(retry_workflow.reload.artifact("landing_repair_outcomes").first).to include(
        "outcome" => "inconclusive_no_op"
      )
    end

    it "does not verify a no-op when the successful rerun did not include the failing grader command" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      landing_fix = Step.create!(
        workflow: retry_workflow,
        kind: "landing_fix",
        position: 20,
        iteration: 2,
        loop_id: "grade-loop"
      )
      LandingRepairOutcome.record!(
        step: landing_fix,
        outcome: "inconclusive_no_op",
        evidence: {
          "repair_head_sha" => "unchanged-head",
          "failing_context" => [ { "grader" => "rspec", "command" => "bin/rspec" } ]
        }
      )
      collect = Step.create!(
        workflow: retry_workflow,
        kind: "grader_collect",
        position: 22,
        iteration: 2,
        loop_id: "grade-loop",
        state: "succeeded"
      )
      Step.create!(
        workflow: retry_workflow,
        kind: "grader",
        position: 21,
        iteration: 2,
        loop_id: "grade-loop",
        state: "succeeded",
        details: { "name" => "frontend-lint", "command" => "npm run lint" }
      )
      retry_workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "unchanged-head")

      LandingRepairOutcome.verify_latest_no_change!(collect)

      expect(retry_workflow.reload.artifact("landing_repair_outcomes").last).to include(
        "outcome" => "inconclusive_no_op"
      )
    end

    it "charges the landing repair budget only when a repair commit was produced" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 2)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])
      described_class.fail_from(first_collect)

      first_fix = retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 2)
      LandingRepairOutcome.record!(step: first_fix, outcome: "committed_repair")
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/b_spec.rb])
      described_class.fail_from(second_collect)

      second_fix = retry_workflow.steps.find_by!(kind: "landing_fix", iteration: 3)
      LandingRepairOutcome.record!(step: second_fix, outcome: "committed_repair")
      third_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 3)
      add_failed_grader!(retry_workflow, third_collect, failed_tests: %w[spec/c_spec.rb])
      described_class.fail_from(third_collect)

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.failure_reason).to eq("loop_exhausted_after_grader_failure")
      expect(LandingRepairOutcome.counters(workflow: retry_workflow, loop_id: "grade-loop")).to include(
        "repair_iterations" => 2,
        "no_progress_attempts" => 0
      )
    end

    # A grader that timed out was killed before it judged anything, so it is
    # not evidence that the repair stopped making progress. Counting it as a
    # failure stopped merge trains that were still converging -- the failing
    # set "grew" because host pressure had killed a grader that round.
    it "continues a retry_until grader loop when the round's extra failure was a killed grader" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb])
      add_failed_grader!(
        retry_workflow, second_collect,
        failed_tests: %w[react-tests],
        name: "react-tests",
        classification: "timeout"
      )

      WorkflowActivity.synchronously do
        described_class.fail_from(second_collect)
      end

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.artifact(GraderLoopProgress::STOP_ARTIFACT_KEY)).to be_blank
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_present
    end

    # Every failing required grader was killed, so the round measured nothing
    # at all: it must not become the baseline the next real round is judged
    # against either.
    it "does not treat a round of only killed graders as a progress baseline" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(
        retry_workflow, first_collect,
        failed_tests: %w[spec/a_spec.rb],
        classification: "timeout"
      )

      described_class.fail_from(first_collect)

      rounds = Array(retry_workflow.reload.artifact(GraderLoopProgress::ARTIFACT_KEY))
      expect(rounds.last).to include("transient_only" => true, "failing_set" => [])
    end

    # A merge train carried its green grade across a clean rebase, which skips
    # the recovery branch's whole grade loop. The land step after it depends on
    # the skipped grader_collect -- a retry_until barrier -- and a skipped
    # barrier never succeeded, so the step was judged not ready, got no Run,
    # and the train sat queued for two hours with nothing marked failed.
    it "enqueues the step after a retry_until loop whose barriers were all superseded" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      fanout = retry_workflow.steps.find_by!(kind: "grader_fanout")
      collect = retry_workflow.steps.find_by!(kind: "grader_collect")
      push = retry_workflow.steps.find_by!(kind: "push")
      push.update!(depends_on_ids: [ collect.id ])
      [ fanout, collect ].each do |barrier|
        barrier.update!(details: barrier.details.to_h.merge(Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true))
        barrier.skip_with_reason!("landing_validation_cached")
      end

      expect { described_class.advance_from(collect) }.to change { push.reload.runs.count }.by(1)
    end

    it "still waits when the loop's barrier was skipped without retiring the loop" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      collect = retry_workflow.steps.find_by!(kind: "grader_collect")
      push = retry_workflow.steps.find_by!(kind: "push")
      push.update!(depends_on_ids: [ collect.id ])
      collect.skip_with_reason!("landing_validation_cached")

      expect { described_class.advance_from(collect) }.not_to change { push.reload.runs.count }
    end

    it "continues a retry_until grader loop while the failing set shrinks" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      job.update!(
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: 1.hour.ago
      )
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb])

      WorkflowActivity.synchronously do
        expect {
          described_class.fail_from(second_collect)
        }.to change { Run.count }.by(1)
      end

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_present
      expect(job.reload.needs_attention_reason).to be_nil
      expect(grader_loop_decision_for(second_collect)).to have_attributes(
        reason_key: "grader_loop_repair_enqueued",
        metadata: include(
          "outcome" => "grader_loop_repair_enqueued",
          "loop_id" => "grade-loop",
          "iteration" => 2,
          "max_iterations" => 3,
          "loop_node_matched" => true,
          "actual_step_kinds" => %w[ landing_fix grader_fanout grader grader_collect ],
          "comparable_step_kinds" => %w[ landing_fix grader_fanout grader_collect ],
          "progress" => include("verdict" => "continue", "stop" => false, "payload" => nil)
        )
      )
    end

    it "keeps unrelated attention reasons when a retry_until grader loop starts progressing" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      job.update!(
        needs_attention: true,
        needs_attention_reason: Job::INVESTIGATION_ESCALATED_ATTENTION_REASON,
        needs_attention_since: 1.hour.ago
      )
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb])

      expect {
        described_class.fail_from(second_collect)
      }.to change { Run.count }.by(1)

      expect(retry_workflow.reload).to be_queued
      expect(job.reload.needs_attention_reason).to eq(Job::INVESTIGATION_ESCALATED_ATTENTION_REASON)
    end

    it "clears a grader loop attention reason when a later retry_until grader collect succeeds" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb])

      described_class.fail_from(first_collect)
      job.update!(
        needs_attention: true,
        needs_attention_reason: GraderLoopProgress::NO_PROGRESS_REASON,
        needs_attention_since: 1.hour.ago
      )
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      second_collect.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)

      described_class.advance_from(second_collect)

      expect(retry_workflow.steps.find_by(kind: "push").reload.runs.count).to eq(1)
      expect(job.reload.needs_attention_reason).to be_nil
    end

    # The failing set spans every required grader at once, so "the set did
    # not shrink" stopped loops that were working: the repair fixed what it
    # was given and one unrelated spec -- often a flaky one, or a different
    # grader entirely -- failed in the same round. Fixing something is the
    # progress the loop is looking for; the iteration budget is the bound.
    it "continues a retry_until grader loop when a repair trades one failure for another" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb spec/c_spec.rb])

      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.artifact("grader_loop_stop")).to be_blank
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_present
      expect(job.reload.needs_attention_reason).to be_nil
    end

    it "stops a retry_until grader loop when a round fixes nothing and only adds failures" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.artifact("grader_loop_stop")).to include(
        "explanation" => "nothing that was failing is passing now; 1 new failure(s)",
        "failing_set" => contain_exactly("spec/a_spec.rb", "spec/b_spec.rb")
      )
      expect(job.reload.needs_attention_reason).to eq("grader_loop_no_progress")
    end

    # Trading failures round after round is still churn, it just cannot be
    # recognized by looking only at the round before: the loop has to come
    # back to a failing set it already produced.
    it "stops a retry_until grader loop that cycles back to a set it already produced" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 4)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb spec/c_spec.rb])

      described_class.fail_from(second_collect)
      third_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 3)
      add_failed_grader!(retry_workflow, third_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(third_collect)

      expect(retry_workflow.reload).to be_failed
      expect(retry_workflow.artifact("grader_loop_stop")).to include(
        "explanation" => "failing set repeats iteration 1; the loop is cycling",
        "repeated_iteration" => 1
      )
      expect(job.reload.needs_attention_reason).to eq("grader_loop_no_progress")
    end

    it "continues a retry_until grader loop that shrinks the failing set while surfacing a new failure" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/a_spec.rb spec/d_spec.rb])

      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_present
      expect(job.reload.needs_attention_reason).to be_nil
    end

    it "does not measure progress against a round whose graders all failed for infrastructure reasons" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 4)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb])

      described_class.fail_from(first_collect)

      # The workers running this round died (a rolling restart, say), so
      # GraderCollect marked it transient and the dispatcher skipped the
      # repair. Its small failing set describes which workers survived, not
      # the tree, and must not become the yardstick for the next round.
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/z_spec.rb])
      second_collect.update!(
        details: second_collect.details.to_h.merge(Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true)
      )

      described_class.fail_from(second_collect)
      third_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 3)
      add_failed_grader!(retry_workflow, third_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(third_collect)

      expect(retry_workflow.reload).to be_queued
      expect(job.reload.needs_attention_reason).to be_nil
      expect(retry_workflow.artifact("grader_loop_stop")).to be_nil
    end

    it "regrades when the current retry_until round has only cancelled transient graders" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb spec/b_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      second_collect.update!(
        details: second_collect.details.to_h.merge(Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true)
      )

      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_nil
      expect(retry_workflow.steps.find_by(kind: "grader_fanout", iteration: 3)).to be_present
      expect(job.reload.needs_attention_reason).to be_nil
      expect(retry_workflow.artifact("grader_loop_stop")).to be_nil
      expect(retry_workflow.artifact("grader_loop_progress").last).to include(
        "iteration" => 2,
        "failing_set" => [],
        "transient_only" => true
      )
    end

    it "regrades when the current retry_until round has only infrastructure failures" do
      retry_workflow = workflow_with_grader_retry_until(max_iterations: 3)
      first_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      add_failed_grader!(retry_workflow, first_collect, failed_tests: %w[spec/a_spec.rb])

      described_class.fail_from(first_collect)
      second_collect = retry_workflow.steps.find_by!(kind: "grader_collect", iteration: 2)
      add_failed_grader!(retry_workflow, second_collect, failed_tests: %w[spec/infra_spec.rb spec/worker_spec.rb])
      second_collect.update!(
        details: second_collect.details.to_h.merge(Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true)
      )

      described_class.fail_from(second_collect)

      expect(retry_workflow.reload).to be_queued
      expect(retry_workflow.steps.find_by(kind: "landing_fix", iteration: 3)).to be_nil
      expect(retry_workflow.steps.find_by(kind: "grader_fanout", iteration: 3)).to be_present
      expect(job.reload.needs_attention_reason).to be_nil
      expect(retry_workflow.artifact("grader_loop_stop")).to be_nil
      expect(retry_workflow.artifact("grader_loop_progress").last).to include(
        "iteration" => 2,
        "failing_set" => contain_exactly("spec/infra_spec.rb", "spec/worker_spec.rb"),
        "transient_only" => true
      )
    end

    it "defers the next ci_failure retry iteration when the base becomes unhealthy mid-loop" do
      base_sha = "abc1234567890000000000000000000000000000"
      ci_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        state: "running",
        commits_behind_base: 0,
        pr_number: 123,
        pr_checks_state: "failing"
      )
      ci_job.repository.update!(
        main_branch_health_enabled: true,
        last_health_checked_sha: base_sha,
        last_ci_evaluated_sha: base_sha,
        last_graded_sha: base_sha,
        ci_health: "healthy",
        grader_health: "healthy"
      )
      ci_workflow = Workflows::CiFailure.instantiate(
        job: ci_job,
        artifacts: {
          "base_sha" => base_sha,
          "head_sha" => "head123456789000000000000000000000000000",
          "failed_checks" => [ { "name" => "rspec-ci" } ]
        }
      )
      ci_workflow.update!(state: "running", started_at: 1.minute.ago)
      unit = attach_work_unit(ci_workflow, state: "running", kind: "ci_failure")
      first_collect = ci_workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
      first_collect.update_columns(state: "failed")

      ci_job.repository.update!(
        last_health_checked_sha: "older",
        last_ci_evaluated_sha: "older",
        last_graded_sha: "older",
        ci_health: "broken",
        grader_health: "healthy"
      )

      expect {
        described_class.fail_from(first_collect)
      }.not_to change { Run.count }

      second_analyze = ci_workflow.steps.find_by!(kind: "analyze_and_fix", iteration: 2)
      expect(second_analyze).to be_present
      expect(second_analyze.runs).to be_empty
      expect(unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::CiRepairSafety::REASON
      )
      expect(unit.blocked_details).to include(
        "kind" => "base_not_known_healthy",
        "base_sha" => base_sha,
        "phase_step_id" => second_analyze.id,
        "phase_step_kind" => "analyze_and_fix"
      )
      expect(enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }).to be_present

      ci_job.repository.update!(
        last_health_checked_sha: base_sha,
        last_ci_evaluated_sha: base_sha,
        last_graded_sha: base_sha,
        ci_health: "healthy",
        grader_health: "healthy"
      )

      resume = WorkUnits::DeferredPhaseResume.call(ci_workflow.id, second_analyze.id)

      expect(resume).to be_started
      expect(second_analyze.reload.runs.count).to eq(1)
      expect(second_analyze.runs.last.trigger_kind).to eq("ci_failure")
      expect(unit.reload).to have_attributes(
        state: "running",
        blocked_reason: nil
      )
    end

    it "expands the merge_train_land failure branch when base moved" do
      try_workflow = workflow_with_try_merge_train_land_branch
      land = try_workflow.steps.find_by!(kind: "merge_train_land")
      land.update!(details: land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))

      expect {
        described_class.fail_from(land)
      }.to change { try_workflow.steps.count }.by(5)
        .and change { Run.count }.by(1)

      branch_steps = try_workflow.reload.steps.order(:position).to_a
      loop_id = try_workflow.steps.find_by!(kind: "grader_collect").loop_id

      expect(branch_steps.map { |s| [ s.kind, s.position, s.iteration, s.loop_id ] }).to eq([
        [ "merge_train_build",            0, 1, nil ],
        [ "merge_train_land",             1, 1, nil ],
        [ "merge_train_rebase",           2, 1, nil ],
        [ "merge_train_agent_rebase",     3, 1, nil ],
        [ "grader_fanout",                4, 1, loop_id ],
        [ "grader_collect",               5, 1, loop_id ],
        [ "merge_train_land_after_rebase", 6, 1, nil ]
      ])
      expect(land.reload.next_step).to eq(try_workflow.steps.find_by!(kind: "merge_train_rebase"))
      retry_land = try_workflow.steps.find_by!(kind: "merge_train_land_after_rebase")
      expect(retry_land.next_step).to be_nil
      expect(retry_land.details).to include("try_id" => "try-merge-train-land-after-rebase")
      expect(try_workflow.steps.find_by!(kind: "merge_train_rebase").runs.last.trigger_kind).to eq("merge_train")
      expect(land.details).to include(
        "try_branch_expanded" => true,
        "try_branch_failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE
      )
    end

    it "expands the merge_train_land_after_rebase failure branch when the base moves again" do
      try_workflow = workflow_with_try_merge_train_land_branch
      land = try_workflow.steps.find_by!(kind: "merge_train_land")
      land.update!(details: land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))
      described_class.fail_from(land)

      retry_land = try_workflow.steps.find_by!(kind: "merge_train_land_after_rebase")
      retry_land.update!(details: retry_land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))

      expect {
        described_class.fail_from(retry_land)
      }.to change { try_workflow.steps.count }.by(5)
        .and change { Run.count }.by(1)

      expect(try_workflow.reload.steps.order(:position).pluck(:kind)).to eq(%w[
        merge_train_build
        merge_train_land
        merge_train_rebase
        merge_train_agent_rebase
        grader_fanout
        grader_collect
        merge_train_land_after_rebase
        merge_train_rebase
        merge_train_agent_rebase
        grader_fanout
        grader_collect
        merge_train_land_after_rebase
      ])
      expect(retry_land.reload.next_step.kind).to eq("merge_train_rebase")
      expect(try_workflow.steps.order(:position).last.kind).to eq("merge_train_land_after_rebase")
    end

    # The recovery depth is bounded by nesting: the deepest land is a plain
    # Step, not a Try. A plain Step inserted by a branch carries no try_id, and
    # a Step without one used to match any Try of its kind, so the deepest land
    # re-expanded the nested Try on every base move and the bound never held.
    # NY29 (decided A): a conflicting stack-base rebase in pr_open runs the
    # agent conflict resolution, the validation loop and one more pr_open. A
    # second conflict there fails the Workflow instead of resolving again.
    it "resolves a stack-base conflict in pr_open with an agent, once" do
      pr_open_node = Workflows::Base.stack_aware_pr_open(max_iterations: 2)
      try_workflow = Workflow.create!(
        job: job,
        trigger_kind: "initial",
        chain_template: Workflows::Base.serialize_chain_template([ "summarize", pr_open_node ])
      )
      summarize = Step.create!(workflow: try_workflow, kind: "summarize", position: 0, state: "succeeded")
      pr_open = Step.create!(workflow: try_workflow, kind: "pr_open", position: 1, details: { "try_id" => pr_open_node.id })
      summarize.update!(next_step_id: pr_open.id)
      pr_open.update!(details: pr_open.details.merge("failure_code" => Steps::PrOpen::StackBaseRebaseConflict::FAILURE_CODE))

      described_class.fail_from(pr_open)

      expect(try_workflow.reload.steps.order(:position).pluck(:kind)).to eq(%w[
        summarize pr_open stack_base_agent_rebase grader_fanout grader_collect pr_open
      ])
      expect(try_workflow).not_to be_failed
      expect(try_workflow.steps.find_by!(kind: "stack_base_agent_rebase").runs).to exist

      second_pr_open = try_workflow.steps.where(kind: "pr_open").order(:position).last
      second_pr_open.update!(details: second_pr_open.details.merge("failure_code" => Steps::PrOpen::StackBaseRebaseConflict::FAILURE_CODE))

      expect {
        described_class.fail_from(second_pr_open)
      }.not_to change { try_workflow.steps.count }
      expect(try_workflow.reload).to be_failed
    end

    it "hard-fails the plain land at the bottom of the recovery nesting instead of expanding again" do
      try_workflow = workflow_with_try_merge_train_land_branch
      land = try_workflow.steps.find_by!(kind: "merge_train_land")
      land.update!(details: land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))
      described_class.fail_from(land)
      retry_land = try_workflow.steps.find_by!(kind: "merge_train_land_after_rebase")
      retry_land.update!(details: retry_land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))
      described_class.fail_from(retry_land)

      last_land = try_workflow.reload.steps.where(kind: "merge_train_land_after_rebase").order(:position).last
      expect(last_land.details["try_id"]).to be_nil
      last_land.update!(details: last_land.details.merge("failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE))

      expect {
        described_class.fail_from(last_land)
      }.not_to change { try_workflow.steps.count }
      expect(last_land.reload.details).not_to include("try_branch_expanded")
      expect(try_workflow.reload).to be_failed
    end

    it "expands a Try failure branch before the continuation step" do
      try_workflow = workflow_with_try_push_branch
      push = try_workflow.steps.find_by!(kind: "push")
      continuation = try_workflow.steps.find_by!(kind: "auto_merge")
      push.update!(details: push.details.merge("failure_code" => "remote_branch_advanced_rebase_conflict"))
      competing_push = Step.find(push.id)

      expect {
        described_class.fail_from(push)
      }.to change { try_workflow.steps.count }.by(4)
        .and change { Run.count }.by(1)

      branch_steps = try_workflow.reload.steps.order(:position).to_a
      loop_id = try_workflow.steps.find_by!(kind: "grader_collect").loop_id

      expect(branch_steps.map { |step| [ step.kind, step.position, step.iteration, step.loop_id ] }).to eq([
        [ "summarize_amend", 0, 1, nil ],
        [ "push", 1, 1, nil ],
        [ "push_agent_rebase", 2, 1, nil ],
        [ "grader_fanout", 3, 1, loop_id ],
        [ "grader_collect", 4, 1, loop_id ],
        [ "push_after_rebase", 5, 1, nil ],
        [ "auto_merge", 6, 1, nil ]
      ])
      expect(push.reload.next_step).to eq(try_workflow.steps.find_by!(kind: "push_agent_rebase"))
      expect(try_workflow.steps.find_by!(kind: "push_after_rebase").next_step).to eq(continuation)
      expect(try_workflow.steps.find_by!(kind: "push_agent_rebase").runs.last.trigger_kind).to eq("pr_comment")
      expect(push.details).to include(
        "try_branch_expanded" => true,
        "try_branch_failure_code" => "remote_branch_advanced_rebase_conflict"
      )

      expect {
        described_class.fail_from(competing_push)
      }.not_to change { try_workflow.steps.count }
    end

    it "locks the workflow before mutating steps in a Try failure transaction" do
      try_workflow = workflow_with_try_push_branch
      push = try_workflow.steps.find_by!(kind: "push")
      push.update!(details: push.details.merge("failure_code" => "remote_branch_advanced_rebase_conflict"))
      lock_order = []
      # The Workflow row lock is taken through its ancestry (NY40, Lineage).
      allow(Lineage).to receive(:lock!).and_wrap_original do |original, record|
        result = original.call(record)
        lock_order << :workflow if record.is_a?(Workflow) && record.id == try_workflow.id
        result
      end
      allow(push).to receive(:update!).and_wrap_original do |original, *args|
        lock_order << :step
        original.call(*args)
      end

      described_class.fail_from(push)

      expect(lock_order.first(2)).to eq(%i[workflow step])
      expect(try_workflow.steps.find_by!(kind: "push_agent_rebase").runs).to exist
    end

    it "applies placement metadata to dynamically inserted Try failure branches when distributed workflows are enabled" do
      Feature.create!(slug: "distributed_workflow_dag", category: "Operations", name: "Distributed workflow DAG", enabled: true)
      job.repository.update!(distributed_workflow_dag_enabled: true)
      try_workflow = workflow_with_try_push_branch
      push = try_workflow.steps.find_by!(kind: "push")
      push.update!(details: push.details.merge("failure_code" => "remote_branch_advanced_rebase_conflict"))

      described_class.fail_from(push)

      expect(try_workflow.steps.find_by!(kind: "push_agent_rebase").placement_policy).to eq(
        Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
      )
      expect(try_workflow.steps.find_by!(kind: "grader_fanout").placement_policy).to eq(
        Step::PlacementPolicy::CONTROL_PLANE
      )
      expect(try_workflow.steps.find_by!(kind: "grader_collect").placement_policy).to eq(
        Step::PlacementPolicy::CONTROL_PLANE
      )
      expect(try_workflow.steps.find_by!(kind: "push_after_rebase").placement_policy).to eq(
        Step::PlacementPolicy::PINNED_WORKFLOW_WORKSPACE
      )
    end

    it "runs retry_until repair iterations inside an expanded Try branch" do
      try_workflow = workflow_with_try_push_branch
      push = try_workflow.steps.find_by!(kind: "push")
      push.update!(details: push.details.merge("failure_code" => "remote_branch_advanced_rebase_conflict"))
      described_class.fail_from(push)

      grader_collect = try_workflow.reload.steps.find_by!(kind: "grader_collect", iteration: 1)
      push_after_rebase = try_workflow.steps.find_by!(kind: "push_after_rebase")

      expect {
        described_class.fail_from(grader_collect)
      }.to change { try_workflow.steps.count }.by(3)
        .and change { Run.count }.by(1)

      loop_id = grader_collect.loop_id
      expect(try_workflow.reload.steps.order(:position).pluck(:kind, :position, :iteration, :loop_id)).to eq([
        [ "summarize_amend", 0, 1, nil ],
        [ "push", 1, 1, nil ],
        [ "push_agent_rebase", 2, 1, nil ],
        [ "grader_fanout", 3, 1, loop_id ],
        [ "grader_collect", 4, 1, loop_id ],
        [ "landing_fix", 5, 2, loop_id ],
        [ "grader_fanout", 6, 2, loop_id ],
        [ "grader_collect", 7, 2, loop_id ],
        [ "push_after_rebase", 8, 1, nil ],
        [ "auto_merge", 9, 1, nil ]
      ])
      expect(grader_collect.reload.next_step).to eq(try_workflow.steps.find_by!(kind: "landing_fix", iteration: 2))
      expect(try_workflow.steps.find_by!(kind: "grader_collect", iteration: 2).next_step).to eq(push_after_rebase)
      expect(try_workflow.steps.find_by!(kind: "landing_fix", iteration: 2).runs.last).to be_present
    end

    it "starts the loop with adversarial_review alone, reviewing the top-level implement" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)

      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      expect(review_workflow.steps.where(loop_id: review.loop_id, iteration: 1).pluck(:kind)).to eq(%w[ adversarial_review ])
      expect(review_workflow.steps.where(loop_id: review.loop_id).to_a).to eq([ review ])
    end

    it "uses an approved panel aggregate at the collect step to exit the review loop" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      continuation = review.next_step
      review_workflow.steps.where("position >= ?", continuation.position).update_all("position = position + 1")
      collect = Step.create!(
        workflow: review_workflow, kind: "review_panel_collect", position: review.position + 1,
        iteration: 1, loop_id: review.loop_id,
        details: { "panel_review_kind" => "adversarial_review", "panel_id" => "routing-rule-44" },
        next_step: continuation
      )
      review.update!(next_step: collect, details: review.details.merge("panel_fanout" => true))
      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "aggregate" => true, "verdict" => "approved" }
      ])

      expect { described_class.advance_from(collect) }.to change { continuation.runs.count }.by(1)
      expect(review_workflow.steps.where(loop_id: review.loop_id, iteration: 2)).to be_empty
    end

    it "uses a needs_work panel aggregate at the collect step to enqueue repair" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      continuation = review.next_step
      review_workflow.steps.where("position >= ?", continuation.position).update_all("position = position + 1")
      collect = Step.create!(
        workflow: review_workflow, kind: "review_panel_collect", position: review.position + 1,
        iteration: 1, loop_id: review.loop_id,
        details: { "panel_review_kind" => "adversarial_review", "panel_id" => "routing-rule-44" },
        next_step: continuation
      )
      review.update!(next_step: collect, details: review.details.merge("panel_fanout" => true))
      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "aggregate" => true, "verdict" => "needs_work" }
      ])

      expect { described_class.advance_from(collect) }.to change { review_workflow.steps.count }.by(2)
      expect(review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).order(:position).pluck(:kind)).to eq(%w[implement adversarial_review])
    end

    it "materializes the next adversarial review iteration, wired from the review step and into it" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      implement = review_workflow.steps.find_by!(kind: "implement", iteration: 1)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      ProviderSession.create!(
        run: implement.runs.create!(job: job, trigger_kind: "initial"),
        session_id: "implement-1",
        transcript_jsonl: "{}\n"
      )

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { review_workflow.steps.count }.by(2)
        .and change { Run.count }.by(1)

      new_steps = review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).order(:position).to_a
      expect(new_steps.map(&:kind)).to eq(%w[ implement adversarial_review ])
      expect(review.reload.next_step).to eq(new_steps.first)
      expect(new_steps.first.depends_on_step_ids).to eq([ review.id ])
      expect(new_steps.second.depends_on_step_ids).to eq([ new_steps.first.id ])
      expect(new_steps.first.runs.last.parent_session_id).to eq("implement-1")
    end

    it "keeps the repair but omits a contributed review disabled between iterations" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      review_workflow.set_artifact!("review_gate_contributions", [ { "step_kind" => "adversarial_review" } ])
      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" }
      ])
      allow(Workflows::ReviewGateRegistry).to receive(:enabled_for_step_kind).and_call_original
      allow(Workflows::ReviewGateRegistry).to receive(:enabled_for_step_kind)
        .with(
          "adversarial_review",
          job: review_workflow.job,
          agent_step: "implement",
          trigger_kind: "initial",
          syrus_yml: nil
        ).and_return(false)

      expect {
        described_class.advance_from(review)
      }.to change { review_workflow.steps.count }.by(1)

      expect(
        review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).pluck(:kind)
      ).to eq(%w[implement])
    end

    it "retargets a later dependency when inserting an adversarial repair" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 1)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")
      grader_fanout.update!(depends_on_ids: [ review.id ])

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" }
      ])

      described_class.advance_from(review)

      repair = review_workflow.reload.steps.find_by!(
        kind: "implement",
        loop_id: review.loop_id,
        iteration: 2
      )
      expect(repair.depends_on_step_ids).to eq([ review.id ])
      expect(grader_fanout.reload.depends_on_step_ids).to eq([ repair.id ])
    end

    it "uses the implement session, not the reviewer session, for adversarial loop repair continuity" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      implement = review_workflow.steps.find_by!(kind: "implement", iteration: 1)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      implement_run = implement.runs.create!(job: job, trigger_kind: "initial")
      review_run = review.runs.create!(job: job, trigger_kind: "initial")
      ProviderSession.create!(run: implement_run, session_id: "implementer-session", transcript_jsonl: "{}\n")
      ProviderSession.create!(run: review_run, session_id: "reviewer-session", transcript_jsonl: "{}\n")

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" }
      ])
      described_class.advance_from(review)

      repair = review_workflow.steps.find_by!(kind: "implement", iteration: 2)
      expect(repair.runs.sole.parent_session_id).to eq("implementer-session")
    end

    it "always inserts a repair implement after a needs_work verdict, even with the review budget exhausted" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 1)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "still needs work", "verdict" => "needs_work" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { review_workflow.steps.count }.by(1)

      new_steps = review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).order(:position).to_a
      expect(new_steps.map(&:kind)).to eq(%w[ implement ])
      expect(new_steps.first).to be_queued
      expect(review_workflow.steps.where(kind: "adversarial_review", iteration: 2)).to be_empty
    end

    it "runs the final repair implement and proceeds straight to grading, with no further review" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      review1 = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" }
      ])
      described_class.advance_from(review1)
      repair2 = review_workflow.reload.steps.find_by!(kind: "implement", loop_id: review1.loop_id, iteration: 2)
      described_class.advance_from(repair2)
      review2 = review_workflow.reload.steps.find_by!(kind: "adversarial_review", loop_id: review1.loop_id, iteration: 2)

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "needs work", "verdict" => "needs_work" },
        { "iteration" => 2, "critique" => "still needs work", "verdict" => "needs_work" }
      ])

      # Review 2 is the last round `max_iterations: 2` allows, so its
      # needs_work verdict gets a repair-only iteration -- no trailing
      # review left in the budget.
      expect {
        described_class.advance_from(review2)
      }.to change { review_workflow.steps.count }.by(1)

      final_repair = review_workflow.reload.steps.where(loop_id: review1.loop_id, iteration: 3).sole
      expect(final_repair.kind).to eq("implement")
      final_repair.update_columns(state: "succeeded", finished_at: Time.current)

      expect {
        described_class.advance_from(final_repair)
      }.to change { grader_fanout.reload.runs.count }.by(1)

      expect(review_workflow.reload.steps.where(kind: "adversarial_review", iteration: 3)).to be_empty
    end

    it "retargets grader dependencies after a final security-review repair-only iteration" do
      review_workflow = workflow_with_security_review_loop(max_iterations: 1)
      review = review_workflow.steps.find_by!(kind: "security_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")
      grader_fanout.update!(depends_on_ids: [ review.id ])

      review_workflow.set_artifact!("security_review_iterations", [
        { "iteration" => 1, "critique" => "The provider selector is missing.", "verdict" => "needs_work" }
      ])

      described_class.advance_from(review)

      repair = review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).sole
      expect(repair.kind).to eq("implement")
      expect(repair.depends_on_step_ids).to eq([ review.id ])
      expect(grader_fanout.reload.depends_on_step_ids).to eq([ repair.id ])
    end

    it "advances straight to the check-first grade loop when the reviewer approves, without a repair" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "LGTM", "verdict" => "approved" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { grader_fanout.reload.runs.count }.by(1)

      expect(review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2)).to be_empty
      expect(review_workflow.reload.steps.where(loop_id: review.loop_id)).to eq([ review ])
      expect(grader_fanout.reload).to be_queued
      expect(review_workflow.steps.find_by!(kind: "grader_collect")).to be_queued
      expect(review_workflow.reload).not_to be_cancelled
    end

    it "still skips a genuinely redundant agent step when one follows the loop (defensive: no live call site does this today)" do
      review_workflow = workflow_with_adversarial_review_loop_followed_by_security_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "adversarial_review", iteration: 1)
      visual_implement = review_workflow.steps.find_by!(kind: "implement", loop_id: "visual-loop")
      security_review = review_workflow.steps.find_by!(kind: "security_review")

      review_workflow.set_artifact!("adversarial_review_iterations", [
        { "iteration" => 1, "critique" => "LGTM", "verdict" => "approved" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { security_review.reload.runs.count }.by(1)

      expect(visual_implement.reload).to be_skipped
      expect(visual_implement.details).to include("skip_reason" => "adversarial_review_approved")
    end

    it "does not run an implement repair before the first grading pass" do
      review_workflow = workflow_with_adversarial_review_loop(max_iterations: 1)

      expect(review_workflow.steps.order(:position).pluck(:kind)).to eq(
        %w[ prepare implement adversarial_review grader_fanout grader_collect ]
      )
      expect(review_workflow.steps.where(kind: "implement").count).to eq(1)
    end

    it "exits an approved visual review loop straight to grading" do
      review_workflow = workflow_with_security_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "security_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")

      review_workflow.set_artifact!("security_review_iterations", [
        { "iteration" => 1, "critique" => "Looks correct.", "verdict" => "approved" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { grader_fanout.reload.runs.count }.by(1)

      expect(review_workflow.reload.steps.where(loop_id: review.loop_id)).to eq([ review ])
    end

    it "treats a skipped visual review verdict the same as approved" do
      review_workflow = workflow_with_security_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "security_review", iteration: 1)
      grader_fanout = review_workflow.steps.find_by!(kind: "grader_fanout")

      review_workflow.set_artifact!("security_review_iterations", [
        { "iteration" => 1, "critique" => "Backend-only change, not visually testable.", "verdict" => "skipped" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { grader_fanout.reload.runs.count }.by(1)

      expect(review_workflow.reload.steps.where(loop_id: review.loop_id)).to eq([ review ])
    end

    it "always inserts a repair implement after a visual review needs_work verdict, even with the budget exhausted" do
      review_workflow = workflow_with_security_review_loop(max_iterations: 1)
      review = review_workflow.steps.find_by!(kind: "security_review", iteration: 1)

      review_workflow.set_artifact!("security_review_iterations", [
        { "iteration" => 1, "critique" => "The banner overlaps the nav.", "verdict" => "needs_work" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { review_workflow.steps.count }.by(1)

      new_steps = review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).order(:position).to_a
      expect(new_steps.map(&:kind)).to eq(%w[ implement ])
      expect(new_steps.first).to be_queued
    end

    it "pairs the repair with another visual review when budget remains after a needs_work verdict" do
      review_workflow = workflow_with_security_review_loop(max_iterations: 2)
      review = review_workflow.steps.find_by!(kind: "security_review", iteration: 1)

      review_workflow.set_artifact!("security_review_iterations", [
        { "iteration" => 1, "critique" => "The banner overlaps the nav.", "verdict" => "needs_work" }
      ])

      expect {
        described_class.advance_from(review)
      }.to change { review_workflow.steps.count }.by(2)

      new_steps = review_workflow.reload.steps.where(loop_id: review.loop_id, iteration: 2).order(:position).to_a
      expect(new_steps.map(&:kind)).to eq(%w[ implement security_review ])
    end

    # Fixes a `needs_work` verdict on the last review round used to
    # produce zero repair attempts (rounds: 1) or drop a review opinion one
    # round early (rounds: 2+, off-by-one). Every round now gets exactly one
    # repair reaction, and the loop only goes repair-only once the Nth
    # review's own verdict is needs_work -- see the table in the
    # "Unify review loops" issue.
    [ 1, 2, 3 ].each do |rounds|
      it "rounds: #{rounds} -- adversarial review, always-approved exits after the first review with no repair" do
        review_workflow = workflow_with_adversarial_review_loop(max_iterations: rounds)

        sequence = drive_review_loop!(
          review_workflow, review_kind: "adversarial_review", agent_kind: "implement",
          artifact_key: "adversarial_review_iterations", verdicts: %w[ approved ]
        )

        expect(sequence).to eq([ [ "adversarial_review", 1 ] ])
      end

      it "rounds: #{rounds} -- adversarial review, skipped exits after the first review with no repair" do
        review_workflow = workflow_with_adversarial_review_loop(max_iterations: rounds)

        sequence = drive_review_loop!(
          review_workflow, review_kind: "adversarial_review", agent_kind: "implement",
          artifact_key: "adversarial_review_iterations", verdicts: %w[ skipped ]
        )

        expect(sequence).to eq([ [ "adversarial_review", 1 ] ])
      end

      it "rounds: #{rounds} -- adversarial review, always-needs_work seeks exactly #{rounds} review opinions, each reacted to with a repair" do
        review_workflow = workflow_with_adversarial_review_loop(max_iterations: rounds)

        sequence = drive_review_loop!(
          review_workflow, review_kind: "adversarial_review", agent_kind: "implement",
          artifact_key: "adversarial_review_iterations", verdicts: Array.new(rounds, "needs_work")
        )

        expect(sequence).to eq((1..rounds).flat_map { |n| [ [ "adversarial_review", n ], [ "implement", n + 1 ] ] })
      end

      it "rounds: #{rounds} -- visual review, always-approved exits after the first review with no repair" do
        review_workflow = workflow_with_security_review_loop(max_iterations: rounds)

        sequence = drive_review_loop!(
          review_workflow, review_kind: "security_review", agent_kind: "implement",
          artifact_key: "security_review_iterations", verdicts: %w[ approved ]
        )

        expect(sequence).to eq([ [ "security_review", 1 ] ])
      end

      it "rounds: #{rounds} -- visual review, always-needs_work seeks exactly #{rounds} review opinions, each reacted to with a repair" do
        review_workflow = workflow_with_security_review_loop(max_iterations: rounds)

        sequence = drive_review_loop!(
          review_workflow, review_kind: "security_review", agent_kind: "implement",
          artifact_key: "security_review_iterations", verdicts: Array.new(rounds, "needs_work")
        )

        expect(sequence).to eq((1..rounds).flat_map { |n| [ [ "security_review", n ], [ "implement", n + 1 ] ] })
      end
    end
  end

  # Drives an adversarial_review or security_review loop to completion, one
  # round at a time: appends the given round's verdict to the workflow's
  # review-iterations artifact, advances from the review step, and (unless
  # the verdict was an exit verdict) advances the freshly-inserted repair
  # step too so the next round's review step exists to advance from next.
  # Returns the ordered [kind, iteration] pairs materialized inside the
  # loop, for asserting against the exact sequence the loop produced.
  def drive_review_loop!(workflow, review_kind:, agent_kind:, artifact_key:, verdicts:)
    loop_id = workflow.steps.find_by!(kind: review_kind, iteration: 1).loop_id
    history = []

    verdicts.each_with_index do |verdict, index|
      iteration = index + 1
      review_step = workflow.reload.steps.find_by!(kind: review_kind, loop_id: loop_id, iteration: iteration)
      history << { "iteration" => iteration, "critique" => "round #{iteration}", "verdict" => verdict }
      workflow.set_artifact!(artifact_key, history)

      described_class.advance_from(review_step)

      break if %w[ approved skipped ].include?(verdict)

      repair_step = workflow.reload.steps.find_by(kind: agent_kind, loop_id: loop_id, iteration: iteration + 1)
      described_class.advance_from(repair_step) if repair_step
    end

    workflow.reload.steps.where(loop_id: loop_id).order(:position).pluck(:kind, :iteration)
  end

  def workflow_with_adversarial_review_loop_followed_by_security_review_loop(max_iterations:)
    Workflow.create!(
      job: job,
      trigger_kind: "initial",
      chain_template: [
        { "type" => "step", "kind" => "prepare" },
        { "type" => "step", "kind" => "implement" },
        { "type" => "loop", "max_iterations" => max_iterations, "steps" => %w[ implement adversarial_review ] },
        { "type" => "loop", "max_iterations" => 1, "steps" => %w[ implement security_review ] },
        {
          "type" => "retry_until",
          "max_iterations" => 1,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        }
      ]
    ).tap do |wf|
      prepare = Step.create!(workflow: wf, kind: "prepare", position: 0)
      implement = Step.create!(workflow: wf, kind: "implement", position: 1, state: "succeeded")
      review = Step.create!(workflow: wf, kind: "adversarial_review", position: 2, iteration: 1, loop_id: "review-loop")
      # This visual loop is deliberately built in the old, non-review-first
      # shape (a full [implement, security_review] pair at iteration 1) even
      # though no real call site produces that shape anymore -- it's a
      # regression test for exit_review_loop!'s defensive redundant-step
      # skip, in case a future loop shape reintroduces it.
      visual_implement = Step.create!(workflow: wf, kind: "implement", position: 3, iteration: 1, loop_id: "visual-loop")
      security_review = Step.create!(workflow: wf, kind: "security_review", position: 4, iteration: 1, loop_id: "visual-loop")
      grader_fanout = Step.create!(workflow: wf, kind: "grader_fanout", position: 5, iteration: 1, loop_id: "grade-loop")
      grader_collect = Step.create!(workflow: wf, kind: "grader_collect", position: 6, iteration: 1, loop_id: "grade-loop")
      prepare.update!(next_step_id: implement.id)
      implement.update!(next_step_id: review.id)
      review.update!(next_step_id: visual_implement.id)
      visual_implement.update!(next_step_id: security_review.id)
      security_review.update!(next_step_id: grader_fanout.id)
      grader_fanout.update!(next_step_id: grader_collect.id)
    end
  end

  def workflow_with_adversarial_review_loop(max_iterations:)
    Workflow.create!(
      job: job,
      trigger_kind: "initial",
      chain_template: [
        { "type" => "step", "kind" => "prepare" },
        { "type" => "step", "kind" => "implement" },
        { "type" => "loop", "max_iterations" => max_iterations, "steps" => %w[ implement adversarial_review ] },
        {
          "type" => "retry_until",
          "max_iterations" => 1,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        }
      ]
    ).tap do |wf|
      prepare = Step.create!(workflow: wf, kind: "prepare", position: 0)
      implement = Step.create!(workflow: wf, kind: "implement", position: 1, state: "succeeded")
      review = Step.create!(workflow: wf, kind: "adversarial_review", position: 2, iteration: 1, loop_id: "review-loop")
      grader_fanout = Step.create!(workflow: wf, kind: "grader_fanout", position: 3, iteration: 1, loop_id: "grade-loop")
      grader_collect = Step.create!(workflow: wf, kind: "grader_collect", position: 4, iteration: 1, loop_id: "grade-loop")
      prepare.update!(next_step_id: implement.id)
      implement.update!(next_step_id: review.id)
      review.update!(next_step_id: grader_fanout.id)
      grader_fanout.update!(next_step_id: grader_collect.id)
    end
  end

  def workflow_with_security_review_loop(max_iterations:)
    Workflow.create!(
      job: job,
      trigger_kind: "initial",
      chain_template: [
        { "type" => "step", "kind" => "prepare" },
        { "type" => "step", "kind" => "implement" },
        { "type" => "loop", "max_iterations" => max_iterations, "steps" => %w[ implement security_review ] },
        {
          "type" => "retry_until",
          "max_iterations" => 1,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        }
      ]
    ).tap do |wf|
      prepare = Step.create!(workflow: wf, kind: "prepare", position: 0)
      implement = Step.create!(workflow: wf, kind: "implement", position: 1, state: "succeeded")
      review = Step.create!(workflow: wf, kind: "security_review", position: 2, iteration: 1, loop_id: "security-review-loop")
      grader_fanout = Step.create!(workflow: wf, kind: "grader_fanout", position: 3, iteration: 1, loop_id: "grade-loop")
      grader_collect = Step.create!(workflow: wf, kind: "grader_collect", position: 4, iteration: 1, loop_id: "grade-loop")
      prepare.update!(next_step_id: implement.id)
      implement.update!(next_step_id: review.id)
      review.update!(next_step_id: grader_fanout.id)
      grader_fanout.update!(next_step_id: grader_collect.id)
    end
  end

  def workflow_with_grader_retry_until(max_iterations:)
    Workflow.create!(
      job: job,
      trigger_kind: "auto_merge",
      chain_template: [
        {
          "type" => "retry_until",
          "max_iterations" => max_iterations,
          "repair" => %w[ landing_fix ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        },
        { "type" => "step", "kind" => "push" }
      ]
    ).tap do |wf|
      grader_fanout = Step.create!(workflow: wf, kind: "grader_fanout", position: 0, iteration: 1, loop_id: "grade-loop")
      grader_collect = Step.create!(workflow: wf, kind: "grader_collect", position: 1, iteration: 1, loop_id: "grade-loop")
      push = Step.create!(workflow: wf, kind: "push", position: 2)
      grader_fanout.update!(next_step_id: grader_collect.id)
      grader_collect.update!(next_step_id: push.id)
    end
  end

  def add_failed_grader!(workflow, collect_step, failed_tests:, name: "rspec", classification: nil)
    workflow.steps.where("position >= ?", collect_step.position).update_all([ "position = position + ?", 1 ])
    grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: collect_step.position,
      iteration: collect_step.iteration,
      loop_id: collect_step.loop_id,
      state: "failed",
      details: {
        "name" => name,
        "required" => true,
        "command" => "bin/rspec",
        "exit_code" => 1,
        "output" => failed_tests.join("\n")
      }
    )
    run = grader.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind, state: "failed", iteration: collect_step.iteration)
    if classification
      run.create_run_failure_classification!(
        classification: classification,
        retryable: true,
        classified_at: Time.current
      )
    end
    failures = failed_tests.map do |identity|
      { "suite_name" => identity, "name" => identity, "file_path" => identity, "identity" => identity }
    end
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).and_call_original
    allow(TestEvidenceLookup).to receive(:failed_test_cases_for).with(run, name).and_return(failures)
    collect_step.reload
    grader
  end

  def grader_loop_decision_for(step)
    WorkflowActivityEvent
      .where(event_type: "grader_loop_decision", step: step)
      .order(:id)
      .last
  end

  def workflow_with_loop(max_iterations:)
    Workflow.create!(
      job: job,
      trigger_kind: "manual",
      chain_template: [
        { "type" => "step", "kind" => "prepare" },
        { "type" => "loop", "max_iterations" => max_iterations, "steps" => %w[ implement grade ] },
        { "type" => "step", "kind" => "summarize" },
        { "type" => "step", "kind" => "pr_open" }
      ]
    ).tap do |wf|
      prepare = Step.create!(workflow: wf, kind: "prepare", position: 0)
      implement = Step.create!(workflow: wf, kind: "implement", position: 1, iteration: 1, loop_id: "loop-a")
      grade = Step.create!(workflow: wf, kind: "grade", position: 2, iteration: 1, loop_id: "loop-a")
      summarize = Step.create!(workflow: wf, kind: "summarize", position: 3)
      pr_open = Step.create!(workflow: wf, kind: "pr_open", position: 4)
      prepare.update!(next_step_id: implement.id)
      implement.update!(next_step_id: grade.id)
      grade.update!(next_step_id: summarize.id)
      summarize.update!(next_step_id: pr_open.id)
    end
  end

  describe "Step#after_update_commit advance integration" do
    it "dispatches the next step when a step transitions to succeeded" do
      run = s1.runs.create!(job: job, trigger_kind: "initial")
      run.start!; run.save!
      s1.start!; s1.save!
      expect { s1.succeed!; s1.save! }.to change { s2.runs.count }.by(1)
    end
  end

  describe "Step#after_update_commit fail integration" do
    it "fails the workflow when a step transitions to failed" do
      s1.start!; s1.save!
      s1.fail!; s1.save!
      expect(workflow.reload).to be_failed
    end

    it "routes failed loop grade steps through the dispatcher without failing early" do
      loop_wf = workflow_with_loop(max_iterations: 3)
      loop_wf.start!; loop_wf.save!
      grade = loop_wf.steps.find_by!(kind: "grade", iteration: 1)

      grade.start!; grade.save!
      grade.fail!; grade.save!

      expect(loop_wf.reload).to be_running
      expect(loop_wf.failure_count).to eq(0)
      expect(loop_wf.steps.find_by(kind: "implement", iteration: 2)).to be_present
    end
  end

  def workflow_with_try_merge_train_land_branch
    try_id = "try-merge-train-land"
    Workflow.create!(
      job: job,
      trigger_kind: "merge_train",
      chain_template: [
        { "type" => "step", "kind" => "merge_train_build" },
        {
          "type" => "try",
          "id" => try_id,
          "step" => "merge_train_land",
          "on_failure" => {
            Steps::MergeTrainLand::BaseMoved::FAILURE_CODE => [
              { "type" => "step", "kind" => "merge_train_rebase" },
              { "type" => "step", "kind" => "merge_train_agent_rebase" },
              {
                "type" => "retry_until",
                "max_iterations" => 2,
                "repair" => %w[ landing_fix ],
                "check" => %w[ grader_fanout grader_collect ],
                "repair_first" => false
              },
              {
                "type" => "try",
                "id" => "try-merge-train-land-after-rebase",
                "step" => "merge_train_land_after_rebase",
                "on_failure" => {
                  Steps::MergeTrainLand::BaseMoved::FAILURE_CODE => [
                    { "type" => "step", "kind" => "merge_train_rebase" },
                    { "type" => "step", "kind" => "merge_train_agent_rebase" },
                    {
                      "type" => "retry_until",
                      "max_iterations" => 2,
                      "repair" => %w[ landing_fix ],
                      "check" => %w[ grader_fanout grader_collect ],
                      "repair_first" => false
                    },
                    { "type" => "step", "kind" => "merge_train_land_after_rebase" }
                  ]
                }
              }
            ]
          }
        }
      ]
    ).tap do |wf|
      build = Step.create!(workflow: wf, kind: "merge_train_build", position: 0)
      land  = Step.create!(workflow: wf, kind: "merge_train_land", position: 1, details: { "try_id" => try_id })
      build.update!(next_step_id: land.id)
    end
  end

  def workflow_with_try_push_branch
    try_id = "try-push"
    Workflow.create!(
      job: job,
      trigger_kind: "pr_comment",
      chain_template: [
        { "type" => "step", "kind" => "summarize_amend" },
        {
          "type" => "try",
          "id" => try_id,
          "step" => "push",
          "on_failure" => {
            "remote_branch_advanced_rebase_conflict" => [
              { "type" => "step", "kind" => "push_agent_rebase" },
              {
                "type" => "retry_until",
                "max_iterations" => 2,
                "repair" => %w[ landing_fix ],
                "check" => %w[ grader_fanout grader_collect ],
                "repair_first" => false
              },
              { "type" => "step", "kind" => "push_after_rebase" }
            ]
          }
        },
        { "type" => "step", "kind" => "auto_merge" }
      ]
    ).tap do |wf|
      summarize = Step.create!(workflow: wf, kind: "summarize_amend", position: 0)
      push = Step.create!(workflow: wf, kind: "push", position: 1, details: { "try_id" => try_id })
      auto_merge = Step.create!(workflow: wf, kind: "auto_merge", position: 2)
      summarize.update!(next_step_id: push.id)
      push.update!(next_step_id: auto_merge.id)
    end
  end
end

RSpec.describe StepDispatcher, "phase admission gate", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper

  let(:job_model) { Factories.job_record(state: "queued") }
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "initial") }
  let!(:implement) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:grader_fanout) { Step.create!(workflow: workflow, kind: "grader_fanout", position: 1) }

  before do
    AppSetting.current.update!(workflow_admission_policy: "phase_aware")
    clear_enqueued_jobs
    implement.update!(next_step_id: grader_fanout.id)
    workflow.update!(state: "running", started_at: 1.minute.ago)
    implement.update_columns(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
  end

  def resource_profile(step_kind:, duration: 2_400, cpu: 90.0, io: 40.0, memory: 70.0, grader_name: "")
    WorkflowStepResourceProfile.create!(
      repository: job_model.repository,
      agent_provider: workflow.agent_provider,
      trigger_kind: workflow.trigger_kind,
      step_kind: step_kind,
      grader_name: grader_name,
      job_kind: job_model.kind.to_s,
      sample_count: 40,
      p90_duration_seconds: duration,
      p90_cpu_pressure: cpu,
      p90_io_pressure: io,
      p90_memory_used_percent: memory,
      timeout_rate: 0.0,
      failure_rate: 0.0,
      last_observed_at: Time.current,
      profile_version: WorkflowStepResourceProfile::PROFILE_VERSION
    )
  end

  def worker_pressure!(cpu: 90.0, memory: 50.0)
    WorkerHostHealthSample.create!(
      hostname: "worker-1",
      role: "worker",
      version: "test",
      observed_at: Time.current,
      cpu_pressure_some: cpu,
      memory_used_percent: memory,
      raw_metrics: {}
    )
  end

  it "defers a costly grader phase while worker pressure is high" do
    worker_pressure!
    resource_profile(step_kind: "grader", grader_name: "production-build-boot")

    expect {
      described_class.advance_from(implement)
    }.not_to change { grader_fanout.runs.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq(StepDispatcher::ADMISSION_BLOCK_REASON)
    expect(workflow.artifact("pause_reason")).to eq(StepDispatcher::PAUSE_REASON_ADMISSION)
    expect(workflow.artifact("start_blocked_details")).to include(
      "action" => "delay_until",
      "reason" => "worker_host_pressure_high",
      "phase_step_id" => grader_fanout.id,
      "phase_step_kind" => "grader_fanout"
    )
    recheck_jobs = enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }
    expect(recheck_jobs).to be_present
    expect(recheck_jobs.last[:priority]).to eq(job_model.solid_queue_priority)
  end

  it "fails and defers landing workflows instead of holding the landing lane at a phase boundary" do
    landing_job = Factories.job_record(
      user: job_model.user,
      repository: job_model.repository,
      state: "landing",
      issue_number: 77,
      pr_number: 77,
      branch_name: "syrus/issue-77",
      approved_at: 1.minute.ago,
      approved_via: "operator"
    )
    landing_workflow = Workflow.create!(
      job: landing_job,
      trigger_kind: "auto_merge",
      state: "running",
      started_at: 1.minute.ago
    )
    preflight = Step.create!(
      workflow: landing_workflow,
      kind: "mergeability_preflight",
      position: 0,
      state: "succeeded",
      started_at: 1.minute.ago,
      finished_at: Time.current
    )
    prepare = Step.create!(workflow: landing_workflow, kind: "prepare", position: 1)
    preflight.update!(next_step_id: prepare.id)
    preflight.runs.create!(
      job: landing_job,
      trigger_kind: landing_workflow.trigger_kind,
      agent_provider: landing_workflow.agent_provider,
      state: "succeeded",
      started_at: 1.minute.ago,
      finished_at: Time.current
    )
    delay_until = 10.minutes.from_now
    decision = WorkflowAdmissionBudget::Decision.new(
      action: "delay_until",
      reason: "minimum_progress_floor",
      pressure: { "projected" => { "cpu_pressure" => 105.0 } },
      delay_until: delay_until,
      override: false,
      details: { "candidate_seconds" => 1800 }
    )
    allow(WorkflowAdmissionBudget).to receive(:call).and_call_original
    allow(WorkflowAdmissionBudget).to receive(:call).with(workflow: landing_workflow, step: prepare).and_return(decision)

    expect {
      described_class.advance_from(preflight)
    }.not_to change { prepare.runs.count }

    expect(landing_workflow.reload).to be_running
    expect(landing_workflow.failure_reason).to be_nil
    expect(landing_workflow.artifact("start_blocked_reason")).to eq("landing start blocked: workflow admission budget")
    expect(landing_workflow.artifact("pause_reason")).to be_nil
    expect(landing_workflow.artifact("start_blocked_details")).to include(
      "action" => "delay_until",
      "reason" => "minimum_progress_floor",
      "phase_step_id" => prepare.id,
      "phase_step_kind" => "prepare"
    )
    expect(landing_workflow.artifact("workflow_admission_decision")).to include(
      "action" => "delay_until",
      "reason" => "minimum_progress_floor",
      "phase_step_id" => prepare.id
    )
    expect(landing_job.reload).to be_landing
    expect(landing_job.landing_failure_reason).to be_nil
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
    expect(enqueued_jobs.select { |entry| entry[:job] == WorkflowPhaseAdmissionJob }.last[:at]).to be_within(2.seconds).of(delay_until.to_f)
    expect(enqueued_jobs.select { |entry| entry[:job] == LandingQueueProcessorJob }.last[:at]).to be_within(2.seconds).of(delay_until.to_f)
  end

  it "admits a deferred grader phase when pressure falls" do
    worker_pressure!
    resource_profile(step_kind: "grader", grader_name: "production-build-boot")
    described_class.advance_from(implement)
    WorkerHostHealthSample.delete_all

    expect {
      described_class.resume_deferred_phase(workflow.id, grader_fanout.id)
    }.to change { grader_fanout.runs.count }.by(1)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "resumes a deferred phase after a skipped predecessor" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    implement.update_columns(
      state: "skipped",
      details: { "skipped" => true, "skip_reason" => "adversarial_review_approved" },
      started_at: nil,
      finished_at: 10.minutes.ago
    )
    grader_fanout.runs.destroy_all
    workflow.update!(artifacts: {
      "pause_reason" => StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
      "pause_kind" => "hard_resource_pressure",
      "pause_started_at" => 10.minutes.ago.iso8601,
      "pause_next_check_at" => 1.minute.ago.iso8601,
      "start_blocked_reason" => StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
      "start_blocked_next_check_at" => 1.minute.ago.iso8601,
      "start_blocked_details" => {
        "phase_step_id" => grader_fanout.id,
        "phase_step_kind" => grader_fanout.kind,
        "phase_step_position" => grader_fanout.position
      }
    })

    expect {
      described_class.resume_deferred_phase(workflow.id, grader_fanout.id)
    }.to change { grader_fanout.runs.count }.by(1)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
    expect(workflow.artifact("pause_reason")).to be_nil
  end

  it "does not defer a normal phase for soft pressure under whole-workflow policy" do
    AppSetting.current.update!(workflow_admission_policy: "whole_workflow")
    worker_pressure!
    resource_profile(step_kind: "grader", grader_name: "production-build-boot")

    expect {
      described_class.advance_from(implement)
    }.to change { grader_fanout.runs.count }.by(1)

    expect(workflow.reload.artifact("pause_reason")).to be_nil
    expect(workflow.artifact("start_blocked_reason")).to be_nil
  end

  it "pauses a phase for hard resource pressure under whole-workflow policy" do
    AppSetting.current.update!(workflow_admission_policy: "whole_workflow")
    worker_pressure!(memory: 97.0)

    expect {
      described_class.advance_from(implement)
    }.not_to change { grader_fanout.runs.count }

    expect(workflow.reload.artifact("pause_reason")).to eq(StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY)
    expect(workflow.artifact("pause_kind")).to eq("hard_resource_pressure")
    expect(workflow.artifact("start_blocked_reason")).to eq(StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY)
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
  end

  it "preserves urgent priority semantics at phase boundaries" do
    job_model.update_columns(priority: "urgent")
    worker_pressure!
    resource_profile(step_kind: "grader", grader_name: "production-build-boot")

    expect {
      described_class.advance_from(implement)
    }.to change { grader_fanout.runs.count }.by(1)

    expect(workflow.reload.artifact("workflow_admission_override")).to include(
      "reason" => "urgent_priority_override",
      "override" => true
    )
  end

  it "does not deadlock a phase when no resource profile exists" do
    worker_pressure!

    expect {
      described_class.advance_from(implement)
    }.not_to change { grader_fanout.runs.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq(StepDispatcher::ADMISSION_BLOCK_REASON)
    expect(workflow.artifact("start_blocked_details")).to include(
      "action" => "delay_until",
      "reason" => "worker_host_pressure_high",
      "phase_step_id" => grader_fanout.id,
      "phase_step_kind" => "grader_fanout"
    )
  end
end

RSpec.describe StepDispatcher, "urgent_blocking gate", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job_model) { Factories.job }
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "initial") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  before { s1.update!(next_step_id: s2.id) }

  def create_urgent_job!(state: "queued")
    Factories.job_record(
      user: job_model.user,
      repository: job_model.repository,
      priority: "urgent",
      state: state
    )
  end

  def create_urgent_main_branch_repair_job!(state: "queued")
    Factories.job_record(
      user: job_model.user,
      repository: job_model.repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_number: nil,
      priority: "urgent",
      state: state
    )
  end

  it "does not block when no urgent jobs exist in the repository" do
    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "blocks non-urgent workflows when an open urgent job exists" do
    create_urgent_job!
    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }
    expect(workflow.reload).to be_queued
  end

  it "blocks non-urgent workflows on urgent main branch repair jobs when the repository blocks work on repair" do
    job_model.repository.update!(main_branch_health_enabled: true, main_branch_repair_blocks_work: true)
    create_urgent_main_branch_repair_job!

    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }
    expect(workflow.reload.artifact("start_blocked_reason")).to eq("urgent_job_active")
  end

  it "does not block non-urgent workflows on urgent main branch repair jobs when disabled for the repository" do
    job_model.repository.update!(main_branch_repair_blocks_work: false)
    create_urgent_main_branch_repair_job!

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "still blocks non-urgent workflows on ordinary urgent jobs when main branch repair blocking is disabled" do
    job_model.repository.update!(main_branch_repair_blocks_work: false)
    create_urgent_job!

    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }
    expect(workflow.reload.artifact("start_blocked_reason")).to eq("urgent_job_active")
  end

  it "records urgent_job_active as the block reason" do
    create_urgent_job!
    described_class.start_workflow(workflow)
    expect(workflow.reload.artifact("start_blocked_reason")).to eq("urgent_job_active")
  end

  # Every start block must clear or have a recheck scheduled. The gate also
  # releases when the urgent Job stops progressing (UrgentWorkGate), which
  # wakes nothing -- only closing an urgent Job does -- so without its own
  # recheck the blocked Workflow waited for the reconciler.
  it "schedules its own recheck, like the neighbouring gates" do
    create_urgent_job!
    clear_enqueued_jobs

    described_class.start_workflow(workflow)

    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(WorkflowPhaseAdmissionJob)
  end

  it "logs a warning when blocked by urgent job" do
    create_urgent_job!
    expect(Rails.logger).to receive(:warn).with(include("urgent_job_active"))
    described_class.start_workflow(workflow)
  end

  it "backs off repeated urgent-blocked starts" do
    create_urgent_job!
    attach_work_unit(workflow)
    travel_to(Time.zone.parse("2026-07-15 12:00:00 UTC")) do
      expect(Rails.logger).to receive(:warn).once.with(include("urgent_job_active"))

      described_class.start_workflow(workflow)
      next_check_at = workflow.reload.artifact("start_blocked_next_check_at")

      described_class.start_workflow(workflow)

      expect(workflow.reload.artifact("start_blocked_reason")).to eq("urgent_job_active")
      expect(workflow.artifact("start_blocked_next_check_at")).to eq(next_check_at)
    end
  end

  it "does not block urgent workflows even when other urgent jobs exist" do
    create_urgent_job!
    job_model.update_columns(priority: "urgent")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "does not block main_grader workflows when an urgent job exists" do
    create_urgent_job!
    main_grader_job = Job.create!(
      user: job_model.user,
      repository: job_model.repository,
      kind: "main_grader",
      issue_title: "main_grader:abc123",
      issue_number: nil
    )
    main_grader_workflow = Workflow.create!(
      job: main_grader_job,
      trigger_kind: "main_grader"
    )
    grader_fanout = Step.create!(workflow: main_grader_workflow, kind: "grader_fanout", position: 0)

    expect {
      described_class.start_workflow(main_grader_workflow)
    }.to change { grader_fanout.runs.count }.by(1)
    expect(main_grader_workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "starts the workflow when the formerly urgent job is now closed" do
    create_urgent_job!(state: "closed")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow when the formerly urgent job has failed" do
    create_urgent_job!(state: "failed")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "starts the workflow when the formerly urgent job produced no changes" do
    create_urgent_job!(state: "no_change_needed")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "clears the urgent_job_active block reason when no longer blocked" do
    create_urgent_job!(state: "closed")
    workflow.update!(artifacts: { "start_blocked_reason" => "urgent_job_active" })

    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end
end

RSpec.describe StepDispatcher, "linear Epic sibling implementation gate", :ci_only do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:epic) do
    Factories.epic(
      user: user,
      repository: repository,
      epic_dependency_policy: "linear",
      state: "in_progress"
    )
  end

  def build_workflow(job:, trigger_kind:, step_kind: "implement", artifacts: {})
    workflow = Workflow.create!(job: job, trigger_kind: trigger_kind, artifacts: artifacts)
    step = Step.create!(workflow: workflow, kind: step_kind, position: 0)
    [ workflow, step ]
  end

  # Infrastructure Jobs cannot belong to an Epic, so a main-grader Job is
  # created outside one: the sibling gate keys on the Epic, and the guarantee
  # is still that it never holds this workflow back.
  def epic_job(issue_number:, state: "queued", kind: "issue")
    main_grader = kind == "main_grader"
    Factories.job_record(
      user: user,
      repository: repository,
      epic: main_grader ? nil : epic,
      issue_number: main_grader ? nil : issue_number,
      issue_title: main_grader ? "main_grader:abc123" : "Epic child #{issue_number}",
      kind: kind,
      state: state
    )
  end

  it "admits one sibling at a time and automatically admits the next after backoff" do
    first_job = epic_job(issue_number: 201)
    second_job = epic_job(issue_number: 202)
    first_workflow, first_step = build_workflow(job: first_job, trigger_kind: "initial")
    second_workflow, second_step = build_workflow(job: second_job, trigger_kind: "initial")

    expect { described_class.start_workflow(second_workflow) }.not_to change { Run.count }
    expect(second_workflow.reload.artifact("start_blocked_reason")).to eq(described_class::EPIC_SIBLING_BLOCK_REASON)

    expect { described_class.start_workflow(first_workflow) }.to change { first_step.runs.count }.by(1)

    first_workflow.update_columns(state: "succeeded", finished_at: Time.current)
    travel described_class::START_BLOCKED_BACKOFF + 1.second do
      expect { described_class.start_workflow(second_workflow) }.to change { second_step.runs.count }.by(1)
    end
    expect(second_workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  # The turn used to be read in two queries ("is a sibling running?", then
  # "who is the oldest queued?"). A sibling whose RunJob flipped it to running
  # in between was in neither answer, so both children implemented at once.
  # formal/SyrusModel/EpicTurn.lean (two_query_race).
  it "keeps the turn when the winning sibling starts running between the turn's reads" do
    first_job = epic_job(issue_number: 211)
    second_job = epic_job(issue_number: 212)
    first_workflow, = build_workflow(job: first_job, trigger_kind: "initial")
    second_workflow, = build_workflow(job: second_job, trigger_kind: "initial")
    flipped = false
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      binds = Array(payload[:type_casted_binds].respond_to?(:call) ? payload[:type_casted_binds].call : payload[:type_casted_binds])
      mentions_running = payload[:sql].include?("running") || binds.include?("running")
      next if flipped || !payload[:sql].match?(/FROM [`"]?workflows[`"]?/i) || !mentions_running

      flipped = true
      first_workflow.update_columns(state: "running", started_at: Time.current)
    end

    begin
      expect { described_class.start_workflow(second_workflow) }.not_to change { Run.count }
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end
    expect(flipped).to be(true)
    expect(second_workflow.reload.artifact("start_blocked_reason")).to eq(described_class::EPIC_SIBLING_BLOCK_REASON)
  end

  # A failed sibling does not hold the turn, so the next child may start; the
  # step retry used to reopen the failed Workflow and create its Run without
  # consulting the turn at all. formal/SyrusModel/EpicTurn.lean (retry_bypass).
  it "does not retry a failed child's step while a sibling is implementing" do
    failed_job = epic_job(issue_number: 213, state: "failed")
    running_job = epic_job(issue_number: 214, state: "running")
    failed_workflow, failed_step = build_workflow(job: failed_job, trigger_kind: "initial")
    running_workflow, = build_workflow(job: running_job, trigger_kind: "initial")
    failed_step.update_columns(state: "failed", finished_at: Time.current)
    failed_step.runs.create!(job: failed_job, trigger_kind: "initial", agent_provider: failed_workflow.agent_provider, state: "failed")
    failed_workflow.update_columns(state: "failed", finished_at: Time.current)
    running_workflow.update_columns(state: "running", started_at: 1.minute.ago)
    allow_any_instance_of(Workflow).to receive(:retry_available?).and_return(true)

    result = nil
    expect { result = RetryFailedStepEnqueuer.call(workflow: failed_workflow) }.not_to change { Run.count }

    expect(result).not_to be_success
    expect(result).to be_active_work_lock
    expect(failed_workflow.reload).to be_failed
  end

  it "blocks an older queued workflow when a newer sibling is already running" do
    queued_job = epic_job(issue_number: 204)
    running_job = epic_job(issue_number: 205, state: "running")
    queued_workflow, = build_workflow(job: queued_job, trigger_kind: "initial")
    running_workflow, = build_workflow(job: running_job, trigger_kind: "initial")
    running_workflow.update_columns(state: "running", started_at: 1.minute.ago)

    expect(queued_workflow.id).to be < running_workflow.id
    expect { described_class.start_workflow(queued_workflow) }.not_to change { Run.count }
    expect(queued_workflow.reload.artifact("start_blocked_reason")).to eq(described_class::EPIC_SIBLING_BLOCK_REASON)
  end

  # Regression: a stacked child's initial workflow was queued before its
  # parent's retry, so the child won the oldest-queued turn -- but the child
  # cannot start until the parent has a PR branch, and the parent was held
  # because the child had the turn. Both waited on each other forever.
  it "gives the turn to a stack parent whose child queued first" do
    parent_job = epic_job(issue_number: 220)
    child_job = epic_job(issue_number: 221)
    JobDependency.create!(job: child_job, depends_on_job: parent_job, source: "manual")
    child_workflow, = build_workflow(job: child_job, trigger_kind: "initial")
    parent_workflow, parent_step = build_workflow(job: parent_job, trigger_kind: "retry")
    child_workflow.update_columns(created_at: 1.day.ago)

    expect(described_class.epic_sibling_blocking?(parent_workflow)).to be(false)
    expect(described_class.epic_sibling_blocking?(child_workflow)).to be(true)
    expect { described_class.start_workflow(parent_workflow) }.to change { parent_step.runs.count }.by(1)
  end

  it "keeps the oldest-queued turn when the older sibling's dependency is already satisfied" do
    parent_job = epic_job(issue_number: 222, state: "closed")
    child_job = epic_job(issue_number: 223)
    other_job = epic_job(issue_number: 224)
    JobDependency.create!(job: child_job, depends_on_job: parent_job, source: "manual")
    child_workflow, = build_workflow(job: child_job, trigger_kind: "initial")
    other_workflow, = build_workflow(job: other_job, trigger_kind: "initial")
    child_workflow.update_columns(created_at: 1.day.ago)

    expect(described_class.epic_sibling_blocking?(child_workflow)).to be(false)
    expect(described_class.epic_sibling_blocking?(other_workflow)).to be(true)
  end

  it "does not serialize landing, recovery, or main-grader workflows behind implementation" do
    implementing_job = epic_job(issue_number: 203, state: "running")
    implementing_workflow, = build_workflow(job: implementing_job, trigger_kind: "initial")
    implementing_workflow.update_columns(state: "running", started_at: 1.minute.ago)

    candidates = [
      [ "auto_merge", "mergeability_preflight", "landing", {}, "issue" ],
      [ "rebase", "auto_rebase", "implemented", {}, "issue" ],
      [ "main_grader", "grader_fanout", "queued", {}, "main_grader" ]
    ]

    candidates.each_with_index do |(trigger_kind, step_kind, state, artifacts, job_kind), index|
      job = epic_job(issue_number: 210 + index, state: state, kind: job_kind)
      workflow, step = build_workflow(job: job, trigger_kind: trigger_kind, step_kind: step_kind, artifacts: artifacts)

      expect {
        described_class.start_workflow(workflow)
      }.to change { step.runs.count }.by(1), "expected #{trigger_kind} to bypass the sibling implementation gate"
      expect(workflow.reload.artifact("start_blocked_reason")).not_to eq(described_class::EPIC_SIBLING_BLOCK_REASON)
    end
  end

  # Epic-wide work is not held by the sibling gate either, but it does wait
  # for running member work in its Epic (neither side preempts the other).
  it "holds Epic-wide workflows for running member work, not for the sibling gate" do
    implementing_job = epic_job(issue_number: 204, state: "running")
    implementing_workflow, = build_workflow(job: implementing_job, trigger_kind: "initial")
    implementing_workflow.update_columns(state: "running", started_at: 1.minute.ago)

    [
      [ "merge_train", "merge_train_land", "approved", { "merge_train_id" => 123 } ],
      [ "stack_rebase", "stack_auto_rebase", "implemented", {} ]
    ].each_with_index do |(trigger_kind, step_kind, state, artifacts), index|
      job = epic_job(issue_number: 220 + index, state: state)
      workflow, step = build_workflow(job: job, trigger_kind: trigger_kind, step_kind: step_kind, artifacts: artifacts)

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { step.runs.count }
      expect(workflow.reload.artifact("start_blocked_reason")).to eq(described_class::EPIC_MEMBER_WORK_BLOCK_REASON)
    end
  end
end

RSpec.describe StepDispatcher, "main_health queue gate", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job_model) { Factories.job }
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "initial") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  before { s1.update!(next_step_id: s2.id) }

  def break_main!
    job_model.repository.update!(
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: true,
      ci_health: "broken",
      landing_paused: true
    )
  end

  it "does not create a Run when the repository main_health is broken and landing is paused" do
    break_main!
    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }
    expect(workflow.reload).to be_queued
  end

  it "logs a warning when main is broken and the workflow is left queued" do
    break_main!
    expect(Rails.logger).to receive(:warn).with(include("main_branch_broken"))
    described_class.start_workflow(workflow)
  end

  it "backs off repeated main-health blocked starts" do
    break_main!
    attach_work_unit(workflow)
    travel_to(Time.zone.parse("2026-07-15 12:00:00 UTC")) do
      expect(Rails.logger).to receive(:warn).once.with(include("main_branch_broken"))

      described_class.start_workflow(workflow)
      next_check_at = workflow.reload.artifact("start_blocked_next_check_at")

      described_class.start_workflow(workflow)

      expect(workflow.reload.artifact("start_blocked_reason")).to eq("main_branch_broken")
      expect(workflow.artifact("start_blocked_next_check_at")).to eq(next_check_at)
    end
  end

  it "starts the workflow when broken main has been manually unpaused" do
    job_model.repository.update!(ci_health: "broken", landing_paused: false)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow under isolate-unrelated-failures main breakage policy" do
    job_model.repository.update!(risk_profile: "standard")
    break_main!

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow when landing is paused and main_health is inconclusive" do
    job_model.repository.update!(ci_health: "not_configured", grader_health: "inconclusive", landing_paused: true)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow when landing is paused and main_health is unknown" do
    job_model.repository.update!(ci_health: "unknown", grader_health: "unknown", landing_paused: true)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow when main branch health checking is disabled" do
    job_model.repository.update!(main_branch_health_enabled: false, ci_health: "broken", landing_paused: true)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow when broken-main work pausing is disabled" do
    job_model.repository.update!(ci_health: "broken", landing_paused: true, main_branch_repair_blocks_work: false)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow normally when main_health is healthy" do
    job_model.repository.update!(ci_health: "healthy", grader_health: "healthy", landing_paused: true)
    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "starts the workflow normally when main_health is unknown (default)" do
    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
  end

  it "does not block rebase workflows even when main is broken" do
    break_main!
    rebase_workflow = Workflow.create!(job: job_model, trigger_kind: "rebase")
    rs1 = Step.create!(workflow: rebase_workflow, kind: "auto_rebase", position: 0)

    expect {
      described_class.start_workflow(rebase_workflow)
    }.to change { rs1.runs.count }.by(1)
  end

  it "does not block stack_rebase workflows even when main is broken" do
    break_main!
    sr_workflow = Workflow.create!(job: job_model, trigger_kind: "stack_rebase")
    rs1 = Step.create!(workflow: sr_workflow, kind: "stack_auto_rebase", position: 0)

    expect {
      described_class.start_workflow(sr_workflow)
    }.to change { rs1.runs.count }.by(1)
  end

  it "does not block a fix-main direct job's initial workflow even when main is broken" do
    break_main!
    fix_job = Factories.job_record(
      user: job_model.user,
      repository: job_model.repository,
      kind: "direct",
      issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
      issue_number: nil,
      state: "queued"
    )
    fix_workflow = Workflow.create!(job: fix_job, trigger_kind: "initial")
    fix_step = Step.create!(workflow: fix_workflow, kind: "implement", position: 0)

    expect {
      described_class.start_workflow(fix_workflow)
    }.to change { fix_step.runs.count }.by(1)
  end
end

RSpec.describe StepDispatcher, "landing queue pause gate", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }
  let(:job_model) do
    Factories.job_record(
      user: user,
      repository: repository,
      issue_number: 501,
      pr_number: 501,
      branch_name: "syrus/issue-501",
      state: "landing"
    )
  end
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "auto_merge") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "prepare", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "auto_merge", position: 1) }

  before do
    s1.update!(next_step_id: s2.id)
    attach_work_unit(workflow)
    user.update!(landing_paused: true)
  end

  it "does not create the first run while the landing queue is paused" do
    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("landing_paused")
    expect(workflow.work_unit.reload).to be_blocked
    expect(workflow.work_unit.blocked_reason).to eq("manual_pause")
    expect(workflow.work_unit.blocked_details).to include("start_blocked_reason" => "landing_paused")
  end

  it "does not enqueue the next landing step when the queue is paused mid-workflow" do
    s1.update!(state: "succeeded")
    s1.runs.create!(
      job: job_model,
      trigger_kind: workflow.trigger_kind,
      state: "succeeded",
      started_at: 2.minutes.ago,
      finished_at: 1.minute.ago
    )

    expect {
      described_class.advance_from(s1)
    }.not_to change { s2.runs.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("landing_paused")
    expect(workflow.artifact("start_blocked_details")).to include(
      "phase_step_id" => s2.id,
      "phase_step_kind" => "auto_merge"
    )
  end
end

RSpec.describe StepDispatcher, "stack_dependencies_not_ready block reason", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job_model) { Factories.job }
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "initial") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  before { s1.update!(next_step_id: s2.id) }

  def implemented_parent(**attrs)
    Factories.job_with_run(
      repository: job_model.repository,
      issue_number: SecureRandom.random_number(10_000),
      state: "implemented",
      branch_name: "syrus/issue-#{SecureRandom.hex(3)}",
      pr_number: SecureRandom.random_number(10_000),
      workflow_attrs: { state: "succeeded" },
      step_attrs: { state: "succeeded" },
      run_attrs: { state: "succeeded", head_sha: SecureRandom.hex(20) },
      **attrs
    )
  end

  it "records stack_dependencies_not_ready as the block reason on a non-rebase workflow" do
    prerequisite = Factories.job_with_run(repository: job_model.repository, issue_number: 99)
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")

    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("stack_dependencies_not_ready")
  end

  it "blocks a cross-epic dependent after its upstream approval is withdrawn, then unblocks it when approval is restored" do
    parent_epic = Factories.epic(user: job_model.user, repository: job_model.repository, state: "in_progress")
    child_epic = Factories.epic(user: job_model.user, repository: job_model.repository, state: "in_progress")
    prerequisite = implemented_parent(epic: parent_epic, approved_at: Time.current, approved_via: "operator", state: "approved")
    prerequisite.unapprove!
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")
    job_model.update_columns(epic_id: child_epic.id)

    expect {
      described_class.start_workflow(workflow)
    }.not_to change { s1.runs.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("dependency_approval_withdrawn")

    prerequisite.approve!(via: "operator")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "blocks an epicless dependent after its upstream approval is withdrawn" do
    prerequisite = implemented_parent(approved_at: Time.current, approved_via: "operator", state: "approved")
    prerequisite.unapprove!
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")

    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("dependency_approval_withdrawn")
  end

  it "keeps the pre-approval stacking flow for a parent that was never approved" do
    prerequisite = implemented_parent
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "does not block unrelated jobs in the same repository when another job approval is withdrawn" do
    unrelated = implemented_parent(approved_at: Time.current, approved_via: "operator", state: "approved")
    unrelated.unapprove!

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "still preserves dependency blockers when workflow admission control is disabled" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    prerequisite = Factories.job_with_run(repository: job_model.repository, issue_number: 99)
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")

    expect {
      described_class.start_workflow(workflow)
    }.not_to change { Run.count }

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("stack_dependencies_not_ready")
  end

  it "records dependency_failed when a dependency closed unsuccessfully" do
    prerequisite = Factories.job_record(
      repository: job_model.repository,
      issue_number: 99,
      state: "closed",
      closure_reason: "cancelled"
    )
    dependency = JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")

    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("dependency_failed")
    expect(workflow.artifact("start_blocked_details")).to include(
      "dependencies" => [ include("dependency_id" => dependency.id, "satisfaction_mode" => "success") ]
    )
  end

  it "starts workflows with failed dependencies after an operator override" do
    prerequisite = Factories.job_record(
      repository: job_model.repository,
      issue_number: 99,
      state: "closed",
      closure_reason: "cancelled"
    )
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")
    job_model.update!(dependencies_overridden_at: Time.current, dependencies_overridden_by_user: job_model.user)

    expect {
      described_class.start_workflow(workflow)
    }.to change { s1.runs.count }.by(1)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "clears stack_dependencies_not_ready when the dependency becomes satisfied" do
    prerequisite = Factories.job(repository: job_model.repository, issue_number: 99)
    JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")
    attach_work_unit(workflow)
    workflow.update!(artifacts: { "start_blocked_reason" => "stack_dependencies_not_ready" })

    prerequisite.close_with_reason!("pr_merged")
    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "clears stack_dependencies_not_ready and starts when the only blocking dependency is removed" do
    prerequisite = Factories.job(repository: job_model.repository, issue_number: 99)
    dependency = JobDependency.create!(job: job_model, depends_on_job: prerequisite, source: "manual")
    attach_work_unit(workflow)

    described_class.start_workflow(workflow)
    expect(workflow.reload.artifact("start_blocked_reason")).to eq("stack_dependencies_not_ready")
    expect(s1.runs.count).to eq(0)

    dependency.destroy!

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
    expect(s1.runs.count).to eq(1)
  end

  it "keeps stack_dependencies_not_ready when another dependency is still unsatisfied" do
    first = Factories.job_with_run(repository: job_model.repository, issue_number: 99)
    second = Factories.job_with_run(repository: job_model.repository, issue_number: 100)
    removed_dependency = JobDependency.create!(job: job_model, depends_on_job: first, source: "manual")
    JobDependency.create!(job: job_model, depends_on_job: second, source: "manual")

    described_class.start_workflow(workflow)
    removed_dependency.destroy!

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("stack_dependencies_not_ready")
    expect(s1.runs.count).to eq(0)
  end

  it "does not stack on a ready dependency from another repository" do
    other_repo = Factories.repository(user: job_model.user, owner: "other", name: "api")
    dependency = Factories.job_record(
      user: job_model.user,
      repository: other_repo,
      state: "implemented",
      issue_number: 99,
      branch_name: "syrus/issue-99",
      pr_number: 99
    )
    dependency.runs.create!(trigger_kind: "initial", state: "succeeded", head_sha: "a" * 40)
    JobDependency.create!(job: job_model, depends_on_job: dependency, source: "manual")

    described_class.start_workflow(workflow)

    expect(s1.runs.count).to eq(1)
    expect(job_model.reload.parent_job).to be_nil
    expect(job_model.effective_base_branch).to eq(job_model.repository.default_branch)
  end

  it "does not record the block reason on a rebase workflow (rebase is cancelled instead)" do
    prerequisite = Factories.job_record(repository: job_model.repository, issue_number: 99, state: "closed", closure_reason: "pr_closed")
    blocked_job = Factories.job_record(
      user: job_model.user,
      repository: job_model.repository,
      issue_number: 100,
      state: "approved",
      pr_number: 100,
      branch_name: "syrus/issue-100-#{job_model.id}"
    )
    JobDependency.create!(job: blocked_job, depends_on_job: prerequisite, source: "manual")
    rebase = Workflows::Rebase.instantiate(job: blocked_job)

    described_class.start_workflow(rebase)

    expect(rebase.reload).to be_cancelled
    expect(rebase.artifact("start_blocked_reason")).to eq("dependency_failed")
  end

  context "with approved same-Epic fan-in dependency branches" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:epic) { Factories.epic(user: user, repository: repository, state: "in_progress") }
    let(:job_model) { Factories.job_record(user: user, repository: repository, epic: epic, state: "queued", issue_number: 1577) }

    def approved_dependency(issue_number, branch_name, head_sha)
      dependency = Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        state: "approved",
        issue_number: issue_number,
        branch_name: branch_name,
        pr_number: issue_number
      )
      dependency.runs.create!(trigger_kind: "initial", state: "succeeded", head_sha: head_sha)
      dependency
    end

    it "starts the workflow on a prepared combined base when dependency branches merge cleanly" do
      dep_a = approved_dependency(1574, "syrus/issue-1574", "a" * 40)
      dep_b = approved_dependency(1575, "syrus/issue-1575", "b" * 40)
      dep_c = approved_dependency(1576, "syrus/issue-1576", "c" * 40)
      [ dep_a, dep_b, dep_c ].each { |dependency| Factories.legacy_job_dependency(job: job_model, depends_on_job: dependency) }
      builder = JobStackPreparedBaseBuilder.new(job_model, workflow)
      allow(JobStackPreparedBaseBuilder).to receive(:new).and_call_original
      allow(JobStackPreparedBaseBuilder).to receive(:new).with(job_model, workflow).and_return(builder)
      allow(builder).to receive(:call).and_return(
        JobStackPreparedBaseBuilder::Result.new(
          true,
          "prepared",
          "syrus/prepared-base-#{job_model.id}-#{workflow.id}",
          "d" * 40,
          [],
          "prepared fan-in execution base"
        )
      )

      expect {
        described_class.start_workflow(workflow)
      }.to change { s1.runs.count }.by(1)

      expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
      expect(workflow.artifact("rebase_base_branch")).to eq("syrus/prepared-base-#{job_model.id}-#{workflow.id}")
      expect(workflow.artifact("prepared_stack_base")).to include(
        "succeeded" => true,
        "reason" => "prepared"
      )
    end

    it "records an explicit fan-in blocker when a prepared base cannot be built" do
      dep_a = approved_dependency(1574, "syrus/issue-1574", "a" * 40)
      dep_b = approved_dependency(1575, "syrus/issue-1575", "b" * 40)
      dep_c = approved_dependency(1576, "syrus/issue-1576", "c" * 40)
      [ dep_a, dep_b, dep_c ].each { |dependency| Factories.legacy_job_dependency(job: job_model, depends_on_job: dependency) }
      builder = JobStackPreparedBaseBuilder.new(job_model, workflow)
      allow(JobStackPreparedBaseBuilder).to receive(:new).and_call_original
      allow(JobStackPreparedBaseBuilder).to receive(:new).with(job_model, workflow).and_return(builder)
      allow(builder).to receive(:call).and_return(
        JobStackPreparedBaseBuilder::Result.new(false, "merge_conflict_or_git_error", nil, nil, [], "conflict in app/models/widget.rb")
      )

      expect {
        described_class.start_workflow(workflow)
      }.not_to change { s1.runs.count }

      expect(workflow.reload.artifact("start_blocked_reason")).to eq("stack_fan_in_base_unavailable")
      expect(workflow.artifact("start_blocked_details")).to include(
        "kind" => "fan_in_base_unavailable",
        "action" => include("Land the sibling dependencies")
      )
      expect(workflow.artifact("start_blocked_details")["dependencies"].map { |dependency| dependency["job_id"] }).to contain_exactly(dep_a.id, dep_b.id, dep_c.id)
    end
  end
end

RSpec.describe StepDispatcher, "job_not_ready_for_execution block reason", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job_model) { Factories.job }
  let!(:workflow) { Workflow.create!(job: job_model, trigger_kind: "initial") }
  let!(:s1) { Step.create!(workflow: workflow, kind: "implement", position: 0) }
  let!(:s2) { Step.create!(workflow: workflow, kind: "pr_open", position: 1) }

  before { s1.update!(next_step_id: s2.id) }

  it "records job_not_ready_for_execution when the job is invalid" do
    job_model.update!(validity: "duplicate")

    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to eq("job_not_ready_for_execution")
  end

  it "clears job_not_ready_for_execution when the job becomes valid" do
    job_model.update!(validity: "duplicate")
    workflow.update!(artifacts: { "start_blocked_reason" => "job_not_ready_for_execution" })

    job_model.update!(validity: "valid")
    described_class.start_workflow(workflow)

    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  describe ".record_start_blocked!" do
    it "sets start_blocked_count to 1 on the first call" do
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)

      expect(workflow.reload.artifact("start_blocked_count")).to eq(1)
    end

    it "increments start_blocked_count on repeated calls for the same reason" do
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)

      expect(workflow.reload.artifact("start_blocked_count")).to eq(3)
    end

    it "resets start_blocked_count to 1 when the reason changes" do
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.record_start_blocked!(workflow, "main_branch_broken", backoff: 5.minutes)

      expect(workflow.reload.artifact("start_blocked_count")).to eq(1)
    end

    it "sets start_blocked_next_check_at based on the backoff" do
      travel_to(Time.zone.parse("2026-08-10 12:00:00 UTC")) do
        described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)

        expect(workflow.reload.artifact("start_blocked_next_check_at")).to eq("2026-08-10T12:05:00Z")
      end
    end

    it "clears start_blocked_count on clear_start_blocked!" do
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.record_start_blocked!(workflow, "urgent_job_active", backoff: 5.minutes)
      described_class.clear_start_blocked!(workflow, "urgent_job_active")

      expect(workflow.reload.artifact("start_blocked_count")).to be_nil
    end

    it "clears stale start-block artifacts even after a WorkUnit was unblocked" do
      attach_work_unit(workflow)
      workflow.reload.update!(
        artifacts: workflow.artifacts.to_h.merge(
          "start_blocked_reason" => "manual_pause",
          "pause_reason" => "manual_pause",
          "start_blocked_count" => 2
        )
      )

      described_class.clear_start_blocked!(workflow, "manual_pause")

      expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
      expect(workflow.artifact("pause_reason")).to be_nil
      expect(workflow.artifact("start_blocked_count")).to be_nil
    end
  end
end

RSpec.describe StepDispatcher, "landing start refusal", :ci_only do
  before { AppSetting.current.update!(workflow_admission_control_enabled: true) }
  include ActiveJob::TestHelper
  include StepDispatcherSpecAttachWorkUnit

  let(:job) { Factories.job_with_run }

  def clear_live_worker_queues!
    ensure_solid_queue_test_tables!
    clear_solid_queue_test_tables!
  end

  # A landing start refusal is a WAIT: the landing stays queued with its start
  # block and looks again later. It is never failed, so it cannot spend a retry
  # budget or surrender its place (formal/SyrusModel/LandingSlot.lean
  # refuseStart, refused_not_relaunched).
  let(:landing_job) do
    Factories.job_record(
      user: job.user, repository: job.repository, state: "landing", issue_number: 301, pr_number: 301,
      branch_name: "syrus/issue-301", approved_at: 1.minute.ago, approved_via: "operator"
    )
  end
  let!(:auto_merge) { Workflows::AutoMerge.instantiate(job: landing_job).tap { |workflow| attach_work_unit(workflow) } }

  def expect_parked(reason)
    expect(auto_merge.reload).to be_queued
    expect(auto_merge.failure_reason).to be_nil
    expect(auto_merge.problem_code).to be_nil
    expect(auto_merge.artifact("start_blocked_reason")).to eq(reason)
    expect(auto_merge.artifact("failure_reason")).to be_nil
    expect(auto_merge.first_step.runs).to be_empty
    expect(landing_job.reload).to be_landing
  end

  it "parks the landing when a dependency failed" do
    allow_any_instance_of(Job).to receive(:dependencies_failed_for_execution?).and_return(true)

    expect { described_class.start_workflow(auto_merge) }.not_to change { Workflow.where(state: "failed").count }

    expect_parked(described_class::DEPENDENCY_FAILED_BLOCK_REASON)
  end

  it "parks the landing when its stack is not ready" do
    resolution = instance_double(JobStackResolver::Result, ready?: false, reason: described_class::STACK_BLOCK_REASON, blocker: { "job" => 1 })
    allow_any_instance_of(JobStackResolver).to receive(:resolve!).and_return(resolution)

    described_class.start_workflow(auto_merge)

    expect_parked(described_class::STACK_BLOCK_REASON)
    expect(auto_merge.artifact("start_blocked_details")).to eq("job" => 1)
  end

  it "parks the landing when the Job is not ready for execution" do
    allow_any_instance_of(Job).to receive(:ready_for_execution?).and_return(false)

    described_class.start_workflow(auto_merge)

    expect_parked(described_class::JOB_BLOCK_REASON)
  end

  it "parks the landing when no live worker can place it, without recording a capability hold" do
    clear_live_worker_queues!
    auto_merge.update!(planned_execution_capabilities: { "os" => [ "macos" ] }, planned_execution_source: "explicit")

    described_class.start_workflow(auto_merge)

    expect_parked(RunQueueResolver::BLOCKED_OUTCOME)
    expect(auto_merge.artifact(LandingCapabilityHold::ARTIFACT)).to be_nil
  end

  it "gives the repository landing slot back while parked" do
    allow_any_instance_of(Job).to receive(:dependencies_failed_for_execution?).and_return(true)

    described_class.start_workflow(auto_merge)

    expect(auto_merge.reload.work_unit.work_unit_locks.active.where("lock_key LIKE ?", "#{WorkUnit::LANDING_LOCK_KEY_PREFIX}%")).to be_empty
  end

  it "does not re-record the block while its backoff is active" do
    allow_any_instance_of(Job).to receive(:dependencies_failed_for_execution?).and_return(true)
    described_class.start_workflow(auto_merge)
    count = auto_merge.reload.artifact("start_blocked_count")

    described_class.start_workflow(auto_merge)

    expect(auto_merge.reload.artifact("start_blocked_count")).to eq(count)
  end
end
