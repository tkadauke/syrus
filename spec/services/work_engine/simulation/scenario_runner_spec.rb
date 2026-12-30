require "rails_helper"

RSpec.describe WorkEngine::Simulation::ScenarioRunner, :work_engine_simulation_assertions do
  # A Job that only just entered intake is inside the stalled-intake grace,
  # so the reclassification is gated on time passing. With the clock frozen
  # it never came; skipped once past the grace, it does.
  describe "quiet_time_skip_seconds" do
    def freshly_stalled_intake(runner_options)
      data = YAML.safe_load(Rails.root.join("spec/fixtures/work_engine_simulations/stalled_intake_reclassifies.yml").read, aliases: false)
      data["jobs"]["job"].except!("created_at", "updated_at")
      data["runner"] = runner_options if runner_options
      path = Rails.root.join("tmp", "quiet_time_skip_#{SecureRandom.hex(4)}.yml")
      path.write(data.to_yaml)
      path
    end

    it "stays stuck on a grace-gated recovery without it" do
      path = freshly_stalled_intake(nil)
      expect(described_class.call(path: path).status).to eq("stuck")
    ensure
      FileUtils.rm_f(path) if path
    end

    it "skips the clock once when the run goes quiet, so the recovery fires" do
      path = freshly_stalled_intake("quiet_time_skip_seconds" => 3600)
      result = described_class.call(path: path)

      expect(result.status).to eq("success")
      expect(result.events.join("\n")).to include("clock skipped")
    ensure
      FileUtils.rm_f(path) if path
    end
  end

  SCENARIO_FIXTURE_ROOT = Rails.root.join("spec/fixtures/work_engine_simulations")
  SCENARIOS_WITH_SPECIFIC_ASSERTIONS = %w[
    active_run_on_terminal_step
    crash_after_reopen_restarts_stranded_step
    queued_step_with_terminal_run
    active_work_unit_without_workflow
    already_landed_stack_rebase
    automatic_recovers_failed_implement
    cancelled_retry_until_barrier_blocks_tail
    checkpoint_backed_blocked_stack_recovery
    closed_job_active_work_unit
    codex_overload_initial_retries
    cross_epic_approved_parent_waits_for_merge
    distributed_grader_admission_reroute_collects
    epic_chain_waits_for_operator_approval
    epic_dependency_waits_for_upstream_epic
    epic_merge_train_after_approval_events
    failed_unit_running_workflow_queued_tail
    failed_unit_unfailed_intent
    grader_fanout_worker_loss_stays_in_loop
    grader_fanout_workspace_loss_reconstructs
    grader_fanout_workspace_loss_retries
    healthy_reenqueue_loop_clears_affinity
    happy_path_epic_job_depends_on_external_job_lands
    happy_path_epic_merge_train_lands
    happy_path_epic_with_job_dependencies_lands
    happy_path_job_dependency_dag_lands
    happy_path_job_with_epic_dependency_lands
    happy_path_single_job_lands
    happy_path_two_epic_dependency_lands
    job_dependency_success
    landing_capability_hold_waits_for_environment_repair
    manual_grade_loop_restart_ignores_superseded_failures
    merge_train_unverified_member_reconciles_after_land
    non_agentic_claim_without_process_retries
    operator_recovers_failed_prepare
    operator_recovers_failed_implement
    operator_restarts_from_base
    linear_epic_siblings_implement_in_turn
    parallel_grader_worker_loss_retries
    parallel_landing_lanes_survive_a_failed_unit
    pinned_host_admission_deferral_budget_reenqueues_elsewhere
    queued_job_with_published_pr_converges
    queued_step_without_run
    queued_workflow_with_failed_step
    queued_workflow_without_first_run
    repeated_pr_open_failure_retry_recovers
    requested_intent_without_active_unit
    required_review_barrier_recovers_unsafe_tail
    retryable_merge_train_build_rebuilds
    running_step_with_terminal_run
    running_workflow_with_failed_step
    same_epic_approved_chain_runs_to_next_approval
    same_epic_approved_parent_unblocks_child
    single_initial_success
    stale_active_merge_train_blocks_landing
    stale_initial_intent_after_successful_retry
    stalled_intake_reclassifies
    succeeded_merge_train_failed_member_reconciliation
    succeeded_unit_unsatisfied_intent
    superseded_ci_repair_base_resolves
    superseded_ci_repair_behind_main_repair_resolves
    superseded_unit_uncancelled_intent
    terminal_bundle_train_final_fix_rebuilds
    terminal_cleanup_cancelled_retry_recovers
    terminal_work_unit_active_lock
    terminal_workflow_active_descendants
    urgent_landing_preempts_blocked_epic_train
    waiting_intent_with_active_unit
    worker_died_retries_once
    workspace_missing_diagnostic
    zombie_terminal_unit_orphaned_run
  ].freeze

  self.use_transactional_tests = false

  around do |example|
    # These scenarios intentionally exercise thousands of real persistence
    # operations. SQL and application logging are orthogonal to the
    # state-machine behavior under test; formatting every statement, callback
    # broadcast, and queued-job event substantially slows the suite.
    Rails.logger.silence do
      PerformanceLogging.suppress do
        WorkEngine::Simulation::ScenarioExecution.wrap { example.run }
      end
    end
  end

  before do
    stub_no_workflow_judges

    # Scenario assertions cover persisted state-machine convergence. Building
    # realtime presentation payloads for every committed Workflow, Step, and
    # Run transition is orthogonal and accounts for substantial suite time.
    [ Workflow, Step, Run ].each do |model|
      allow_any_instance_of(model).to receive(:broadcast_job_progress_event)
    end
    allow(App::ProviderAvailability).to receive(:broadcast_changed)
  end

  # The Lean oracle conformance spec compares the two reconcilers through this
  # seam on every intermediate world (DOC-44 Phase 2).
  it "calls the tick observer once per tick, before the reconciler acts" do
    ticks = []
    pending_at_start = nil
    result = described_class.call(
      path: SCENARIO_FIXTURE_ROOT.join("queued_step_without_run.yml"),
      max_ticks: 50,
      tick_observer: lambda do |tick|
        ticks << tick
        next unless tick.zero?

        pending_at_start = Step.find_by!(kind: "implement", state: "queued", workflow: Workflow.joins(:job)
          .where(jobs: { issue_title: "Queued step without run" }))
        expect(pending_at_start.runs).to be_empty
      end
    )

    expect(ticks).to eq((0...result.ticks).to_a)
    expect(pending_at_start.reload.runs).to exist
  end

  # A scenario that declares its own `max_ticks` (a long outage, say) gets
  # that budget, exactly as bin/simulator runs it; the rest keep 50. Forcing
  # 50 on every scenario made a 60-tick outage scenario unfinishable here
  # while it passed under bin/simulator.
  def run_scenario(name, max_ticks: nil)
    path = SCENARIO_FIXTURE_ROOT.join("#{name}.yml")
    declared = YAML.safe_load_file(path, aliases: true).to_h["max_ticks"]
    described_class.call(path: path, max_ticks: max_ticks || declared.presence || 50)
  end

  def expected_statuses_for(name)
    data = YAML.safe_load(
      SCENARIO_FIXTURE_ROOT.join("#{name}.yml").read,
      permitted_classes: [ Symbol ],
      aliases: false
    ).to_h
    Array(data.fetch("expected_status", nil).presence || %w[success waiting]).map(&:to_s)
  end

  it "does not relaunch a capability-blocked landing before its worker environment is repaired" do
    previous_id = Workflow.maximum(:id).to_i
    parked = nil
    result = described_class.call(
      path: SCENARIO_FIXTURE_ROOT.join("landing_capability_hold_waits_for_environment_repair.yml"),
      tick_observer: lambda do |tick|
        next unless tick == 29 # Last tick before the worker is repaired.

        parked = Workflow.where(id: (previous_id + 1).., trigger_kind: "auto_merge", state: "queued").sole
        expect(parked.artifact("start_blocked_reason")).to eq(RunQueueResolver::BLOCKED_OUTCOME)
        expect(parked.runs).to be_empty
      end
    )

    expect(result).to be_success
    expect(result.events.grep(/landing_queue dispatched/).size).to eq(1)
    expect(parked.reload).to be_succeeded
    expect(parked.job_id).to eq(result.job_ids.sole)
    expect(parked.job.auto_retry_attempts).to be_empty
  end

  it "drives a queued initial workflow to an implemented job" do
    # An unscoped pass would cancel this other Job's active workflow.
    unrelated = Factories.job_with_run(state: "running", workflow_attrs: { state: "running" },
      step_attrs: { state: "running" }, run_attrs: { state: "running" })
    unrelated.update_columns(state: "closed", finished_at: Time.current)

    result = run_scenario("single_initial_success")

    expect(result).to be_success
    expect(Job.find(result.job_ids.first)).to be_implemented
    expect(unrelated.latest_workflow.reload).to be_running
    expect(unrelated.runs.sole).to be_running
  end

  it "executes the recommended recovery through the Job page retry mode" do
    result = run_scenario("operator_recovers_failed_prepare")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    expect(job).to be_implemented
    expect(job.recovery_interventions.last).to have_attributes(
      actor_type: "operator",
      origin: "simulation",
      recovery_kind: "timeout"
    )
  end

  it "reopens the same next step for operator and automatic recovery" do
    operator_result = run_scenario("operator_recovers_failed_implement")
    operator_job = Job.find(operator_result.job_ids.first)
    operator_step = operator_job.recovery_interventions.last.resulting_step.kind

    automatic_result = run_scenario("automatic_recovers_failed_implement")
    automatic_job = Job.find(automatic_result.job_ids.first)
    automatic_step = Step.joins(:workflow, :runs)
      .where(workflows: { job_id: automatic_job.id }, kind: "implement", runs: { state: "succeeded" }).last.kind

    expect(operator_result).to be_success
    expect(automatic_result).to be_success
    expect(operator_step).to eq("implement")
    expect(automatic_step).to eq(operator_step)
  end

  it "does not invent a replacement Job when recovery is undeclared" do
    result = run_scenario("operator_restarts_from_base")

    expect(result).to be_success
    original, dependent = Job.where(id: result.job_ids.first(2)).order(:id)
    expect(original.reload).to be_failed
    expect(dependent.dependencies.sole.depends_on_job).to eq(original)
    expect(original.recovery_interventions).to be_empty
  end

  it "cancels an unsafe persisted tail while a required review barrier is unresolved" do
    result = run_scenario("required_review_barrier_recovers_unsafe_tail")

    expect(result).to be_success
    workflow = Job.find(result.job_ids.first).latest_workflow
    unsafe_run = workflow.steps.find_by!(kind: "pr_open").runs.last
    expect(unsafe_run).to be_cancelled
    expect(workflow.artifact("review_head_barrier_block")).to include(
      "code" => "required_review_head_unresolved",
      "recovered_by" => "work_engine_reconciler"
    )
  end

  it "reconciles a queued Job with a published PR without launching replacement work" do
    result = run_scenario("queued_job_with_published_pr_converges")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    expect(job).to be_implemented
    expect(job.workflows.count).to eq(1)
    expect(job.latest_workflow).to be_cancelled
    expect(WorkUnits::Ownership.active_for_job?(job)).to be false
  end

  it "waits for job dependencies before starting dependent work" do
    result = run_scenario("job_dependency_success")

    expect(result).to be_success
    parent, child = Job.where(id: result.job_ids).order(:id).to_a
    expect(parent).to be_implemented
    expect(child).to be_implemented
    implemented = StateTransition.find_by!(subject: parent, to_state: "implemented")
    first_start = StateTransition.where(subject: child.runs, to_state: "running").minimum(:id)
    expect(first_start).to be > implemented.id
    expect(result.events.grep(/#{child.slug}.*active lock/)).to be_empty
  end

  it "allows an approved parent inside the same epic to unblock dependent implementation" do
    result = run_scenario("same_epic_approved_parent_unblocks_child")

    expect(result).to be_success
    parent, child = Job.where(id: result.job_ids).order(:id).to_a
    expect(parent).to be_approved
    expect(child).to be_implemented
  end

  it "lands an approved upstream Epic train before running cross-Epic dependent work" do
    result = run_scenario("cross_epic_approved_parent_waits_for_merge")

    expect(result).to be_success
    parent, child = Job.where(id: result.job_ids).order(:id).to_a
    expect(parent).to be_closed
    expect(child).to be_implemented
  end

  it "treats operator approval as a valid waiting outcome" do
    result = run_scenario("epic_chain_waits_for_operator_approval")

    expect(result).to be_waiting
    first, second, third = Job.where(id: result.job_ids).order(:id).to_a
    expect(first).to be_implemented
    expect(second).to be_implemented
    expect(third).to be_implemented
    expect(result.wait_reasons.join("\n")).to include(first.slug)
  end

  it "runs same-epic approved chains until the next approval boundary" do
    result = run_scenario("same_epic_approved_chain_runs_to_next_approval")

    expect(result).to be_waiting
    first, second, third = Job.where(id: result.job_ids).order(:id).to_a
    expect(first).to be_approved
    expect(second).to be_implemented
    expect(third).to be_implemented
  end

  it "serializes same-Epic implementation even without dependency edges" do
    result = run_scenario("linear_epic_siblings_implement_in_turn")

    expect(result).to be_success
    jobs = Job.where(id: result.job_ids).order(:id).to_a
    expect(jobs).to all(be_implemented)
  end

  it "lets an urgent landing preempt and then resume a blocked Epic train without duplicate work" do
    result = run_scenario("urgent_landing_preempts_blocked_epic_train")

    expect(result).to be_success
    tip, urgent = Job.where(id: result.job_ids).order(:id).to_a
    expect([ tip, urgent ]).to all(be_closed)
    expect(result.events.join("\n")).to include("urgent_blocked_landing_slot")
    expect(urgent.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
    expect(tip.workflows.where(trigger_kind: "merge_train").count).to eq(1)
    scenario_locks = WorkUnitLock.active.joins(work_unit: :work_unit_members)
      .where(work_unit_members: { job_id: result.job_ids })
    expect(scenario_locks.where("lock_key LIKE ?", "landing:repository:%")).to be_empty
    expect(scenario_locks.where("lock_key LIKE ?", "job:%")).to be_empty
  end

  it "lands three units in parallel lanes while one of them fails and retries" do
    result = run_scenario("parallel_landing_lanes_survive_a_failed_unit")

    expect(result).to be_success
    jobs = Job.where(id: result.job_ids).order(:id).to_a
    expect(jobs).to all(be_closed)
    # All three units were validating at once: each one's landing preflight ran
    # before any of them reached its merge.
    first_merge_index = result.events.index { |event| event.match?(/RUN-\d+ auto_merge ->/) }
    preflights = result.events.first(first_merge_index).grep(/RUN-\d+ mergeability_preflight ->/)
    expect(preflights.size).to eq(3)
    # The failing unit retried on its own -- the dispatcher reruns its
    # transient merge failure in place after the provider backoff -- and the
    # other two merged exactly once.
    expect(result.events.grep(/auto_merge -> success/).size).to eq(3)
    expect(result.events.grep(/auto_merge -> .*BadGateway/).size).to eq(1)
    expect(jobs.second.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
    expect(jobs.first.workflows.where(trigger_kind: "auto_merge").count).to eq(1)
  end

  it "lands an approved upstream Epic train before releasing its downstream Epic" do
    result = run_scenario("epic_dependency_waits_for_upstream_epic")

    expect(result).to be_success
    upstream, downstream = Job.where(id: result.job_ids).order(:id).to_a
    expect(upstream).to be_closed
    expect(downstream).to be_implemented
  end

  it "applies operator approval events and drains an epic merge train" do
    result = run_scenario("epic_merge_train_after_approval_events")

    expect(result).to be_success
    jobs = Job.where(id: result.job_ids).order(:id).to_a
    expect(jobs).to all(be_closed)
    expect(result.events.join("\n")).to include("landing_queue dispatched")
    expect(result.events.join("\n")).to include("merge_train_land")
  end

  it "reproduces the already-landed stack-rebase regression and closes an already-landed failed stack member" do
    result = run_scenario("already_landed_stack_rebase")

    expect(result).to be_success
    root, child = Job.where(id: result.job_ids).order(:id).to_a
    expect(root).to be_closed
    expect(root.closure_reason).to eq("pr_merged")
    expect(child).to be_closed
    expect(result.events.join("\n")).to include("stack_auto_rebase")
  end

  it "repairs a succeeded merge train whose member reconciliation left jobs open" do
    result = run_scenario("succeeded_merge_train_failed_member_reconciliation")

    expect(result).to be_success
    root, child = Job.where(id: result.job_ids).order(:id).to_a
    expect(root).to be_closed
    expect(child).to be_closed
    expect(MergeTrainMember.where(job: [ root, child ]).pluck(:state)).to all(eq("merged"))
    expect(result.events.join("\n")).to include("succeeded_merge_train_failed_member_reconciliation")
  end

  it "fails stale active merge trains with no runtime owner so landing can rebuild" do
    result = run_scenario("stale_active_merge_train_blocks_landing")

    expect(result).to be_success
    alpha, beta = Job.where(id: result.job_ids).order(:id).to_a
    expect(alpha).to be_closed
    expect(beta).to be_closed
    expect(result.events.join("\n")).to include("stale_active_merge_train_without_runtime")
    expect(result.events.join("\n")).to include("merge_train_land")
  end

  it "rebuilds retryable merge-train build failures without requiring the old workspace" do
    result = run_scenario("retryable_merge_train_build_rebuilds")

    expect(result).to be_success
    expect(Job.where(id: result.job_ids).pluck(:state)).to all(eq("closed"))
    expect(result.events.join("\n")).to include("merge_train_assemble")
    expect(result.events.join("\n")).to include("merge_train_land")
  end

  it "keeps a merged integration successful while reconciling an unverified member separately" do
    result = run_scenario("merge_train_unverified_member_reconciles_after_land")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    expect(job).to be_closed
    workflows = job.workflows.where(trigger_kind: "merge_train").order(:id).to_a
    expect(workflows).to all(be_succeeded)
    expect(workflows.first.steps.find_by!(kind: "merge_train_land")).to be_succeeded
    expect(MergeTrainMember.where(job: job).pluck(:state)).to all(eq("merged"))
    expect(result.events.join("\n")).to include("repair_merge_train_member_reconciliation")
  end

  it "recovers an automatic grader-fanout worker loss inside the same grade loop" do
    result = run_scenario("grader_fanout_worker_loss_stays_in_loop")

    expect(result).to be_success
    workflow = Job.find(result.job_ids.first).workflows.find_by!(trigger_kind: "initial")
    grade_steps = workflow.steps.where(kind: %w[grader_fanout grader grader_collect])
    expect(grade_steps.distinct.pluck(:loop_id)).to eq([ "grade-loop" ])
    expect(grade_steps.distinct.pluck(:iteration)).to eq([ 2 ])
    expect(workflow.artifact("manual_grade_loop_restarts")).to be_nil
  end

  it "reroutes a pressured distributed grader on shared storage and completes collection" do
    result = run_scenario("distributed_grader_admission_reroute_collects")

    expect(result).to be_success, <<~MESSAGE
      events:
      #{result.events.join("\n")}
      stuck:
      #{result.stuck_reasons.join("\n")}
    MESSAGE
    expect(result.events.join("\n")).to include(
      "admission rerouted grader:lint from worker-pressured to worker-idle on worker-worker-idle",
      "grader_collect -> {\"status\" => \"success\""
    )
    expect(Job.find(result.job_ids.first)).to be_implemented
  end

  it "rebuilds a terminal bundle train even when the poisoned workflow still owns runtime" do
    result = run_scenario("terminal_bundle_train_final_fix_rebuilds")

    expect(result).to be_success
    expect(Job.where(id: result.job_ids).pluck(:state)).to all(eq("closed"))
    expect(result.events.join("\n")).to include("merge_train_assemble")
    expect(result.events.join("\n")).to include("merge_train_land")
  end

  it "retries a parallel grader when its worker disappears mid-run" do
    result = run_scenario("parallel_grader_worker_loss_retries")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("lost worker worker-lost")
    expect(result.events.join("\n")).to include("running_run_without_live_worker_evidence")
    job = Job.find(result.job_ids.first)
    expect(job).to be_implemented
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    semantic_failure = workflow.steps.find_by!(kind: "grader", iteration: 1, details: { "name" => "frontend-lint" })
    first_collect = workflow.steps.find_by!(kind: "grader_collect", iteration: 1)
    expect(semantic_failure).to be_failed
    expect(semantic_failure.latest_run.agent_outcome).not_to eq(AutoRetryAttempt::WORKER_DIED_CLASSIFICATION)
    expect(first_collect).to be_failed
    expect(first_collect.runs).to exist
  end

  it "repairs a queued Run stuck in a healthy re-enqueue loop by clearing affinity" do
    result = run_scenario("healthy_reenqueue_loop_clears_affinity")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("queued_run_in_healthy_reenqueue_loop")
    workflow = Job.find(result.job_ids.first).workflows.find_by!(trigger_kind: "initial")
    expect(workflow.worker_storage_key).not_to eq("storage-loop")
  end

  it "retries non-agentic runs with live queue claims but no live child process before the agent stale threshold" do
    result = run_scenario("non_agentic_claim_without_process_retries")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("running_run_without_live_worker_evidence")
    grader_runs = Run.joins(:step)
      .where(job_id: result.job_ids, steps: { kind: "grader" })
      .order(:id)
      .to_a
    expect(grader_runs.map(&:state)).to eq(%w[failed succeeded])
    expect(grader_runs.first.agent_outcome).to eq(AutoRetryAttempt::WORKER_DIED_CLASSIFICATION)
  end

  it "reroutes a pinned Run after repeated host admission deferrals" do
    result = run_scenario("pinned_host_admission_deferral_budget_reenqueues_elsewhere")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("queued_run_host_admission_deferral_budget_exhausted")
    job = Job.find(result.job_ids.first)
    expect(job).to be_implemented
    expect(job.workflows.find_by!(trigger_kind: "initial").worker_storage_key).to be_present
  end

  it "repairs stalled intake classification before runtime exists" do
    result = run_scenario("stalled_intake_reclassifies", max_ticks: 2)

    expect(result).to be_success
    expect(result.events.join("\n")).to include("repair reclassify_stalled_intake -> applied")
    expect(Job.find(result.job_ids.first).classifier_attempts).to eq(0)
  end

  it "does not relaunch a stale initial intent after a later retry implemented the job" do
    result = run_scenario("stale_initial_intent_after_successful_retry")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    expect(job).to be_implemented
    expect(job.workflows.where(trigger_kind: "initial")).to be_empty
    expect(WorkIntent.find(result.work_intent_ids.first)).to be_satisfied
  end

  it "recovers a transient failure hidden by terminal cleanup without duplicating retry work" do
    result = run_scenario("terminal_cleanup_cancelled_retry_recovers")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    recovered_workflow = job.workflows.find_by!(trigger_kind: "initial")
    failed_run = recovered_workflow.steps.find_by!(kind: "adversarial_review").runs.find_by!(state: "failed")

    expect(job).to be_implemented
    expect(failed_run.run_failure_classification).to have_attributes(
      classification: "provider_transient",
      retryable: true
    )
    expect(AutoRetryAttempt.where(run: failed_run).count).to eq(1)
    expect(job.workflows.where(trigger_kind: "retry").count).to eq(0)
    expect(result.events.join("\n")).to include("retryable_run_failure", "auto retry")
  end

  it "holds repeated publication failures for operator review without restarting a repaired grade loop" do
    result = run_scenario("repeated_pr_open_failure_retry_recovers")

    expect(result).to be_stuck
    job = Job.find(result.job_ids.first)
    workflow = job.workflows.find_by!(trigger_kind: "initial")
    publication = workflow.steps.find_by!(kind: "pr_open")

    expect(job).to be_failed
    expect(workflow).to be_failed
    expect(publication).to be_failed
    expect(publication.runs.where(state: "failed").count).to eq(2)
    expect(publication.runs.where(state: "cancelled").count).to eq(1)
    expect(publication.runs.where(state: "succeeded")).to be_empty
    expect(workflow.steps.where(kind: "grader_fanout").count).to eq(2)
    expect(workflow.runs.active).to be_empty
    expect(result.events.join("\n")).to include("operator_review_nonretryable_failure")
  end

  {
    "happy_path_single_job_lands" => "auto_merge",
    "happy_path_epic_merge_train_lands" => "merge_train_land",
    "happy_path_job_dependency_dag_lands" => "auto_merge",
    "happy_path_two_epic_dependency_lands" => "merge_train_land",
    "happy_path_epic_with_job_dependencies_lands" => "merge_train_land",
    "happy_path_job_with_epic_dependency_lands" => "auto_merge",
    "happy_path_epic_job_depends_on_external_job_lands" => "merge_train_land"
  }.each do |scenario, expected_event|
    it "drains #{scenario}" do
      result = run_scenario(scenario)

      expect(result).to be_success
      expect(Job.where(id: result.job_ids).pluck(:state)).to all(eq("closed"))
      expect(result.events.join("\n")).to include(expected_event)
      if scenario == "happy_path_single_job_lands"
        expect(Job.find(result.job_ids.first)).to have_attributes(
          github_mergeable: true,
          github_mergeable_state: "clean",
          pr_mergeable: true,
          mergeability_checked_at: be_present
        )
      end
    end
  end

  it "normalizes a queued workflow with a nonretryable failed step and waits for an operator" do
    result = run_scenario("queued_workflow_with_failed_step")

    expect(result).to be_waiting
    job = Job.find(result.job_ids.first)
    expect(job).to be_failed
    expect(result.events.join("\n")).to include("queued_workflow_with_failed_step")
    expect(result.events.join("\n")).to include("operator_review_nonretryable_failure")
  end

  # This scenario's implement step never completes (`outcomes.implement:
  # pending`), so it exists to exercise detection and recovery rather than
  # completion -- the fixture declares `expected_status: stuck` for that reason,
  # and the status itself is asserted by the fixture-driven examples above.
  #
  # What matters here is the whole chain: the reconciler notices the missing
  # workspace, the repair fails the unreconstructable attempt, and the retry it
  # schedules actually starts a fresh Workflow. That last link used to be
  # missing. The retry was skipped as "failure is not retryable", nothing
  # further happened, and a single tick settled -- which is how this example
  # came to assert success while the Job it describes would have been
  # abandoned.
  it "recovers an unreconstructable workspace into a fresh workflow" do
    result = run_scenario("workspace_missing_diagnostic", max_ticks: 1)

    events = result.events.join("\n")
    expect(events).to include("reconciler workspace_missing")
    expect(events).to include("repair recover_missing_workspace -> applied")
    expect(events).to include("auto retry 1 retry_workflow -> started")

    job = Job.find(result.job_ids.first)
    expect(job.workflows.count).to eq(2)
    expect(job.latest_workflow).to be_running
  end

  it "reconstructs lost grader-fanout storage and resumes every stranded run" do
    result = run_scenario("grader_fanout_workspace_loss_reconstructs")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("workspace reconstructed")
  end

  it "restores a stranded stacked-child checkpoint once and admits its downstream sibling" do
    result = run_scenario("checkpoint_backed_blocked_stack_recovery")

    expect(result).to be_success
    parent, child, sibling = Job.where(id: result.job_ids).order(:id).to_a
    source = child.workflows.find_by!(trigger_kind: "initial")
    replacements = child.workflows.where(trigger_kind: "base_refresh_retry")
    replacement = replacements.sole

    expect(parent).to be_approved
    expect(child).to be_implemented
    expect(sibling).to be_implemented
    expect(source).to be_blocked
    expect(source.work_unit).to be_failed
    expect(source.runs.active).to be_empty
    expect(replacement.artifacts).to include(
      "checkpoint_sha" => "implementation-sha",
      "checkpoint_source_workflow_id" => source.id
    )
    expect(replacements.count).to eq(1)
    expect(WorkUnit.where(workflow: replacement).count).to eq(1)
    expect(WorkUnits::Ownership.active_for_job?(child)).to be false
    expect(WorkUnits::Ownership.retained_locks_for_job?(child)).to be false
    expect(result.events.grep(/checkpoint_backed_blocked_workflow/).size).to eq(1)
  end

  it "fails unreconstructable grader-fanout storage into an automatic retry path" do
    result = run_scenario("grader_fanout_workspace_loss_retries")

    expect(result).to be_success
    expect(result.events.join("\n")).to include("workspace reconstruction failed")
  end

  # The queued sibling of the running-repair fix: a CI repair still queued
  # behind a main repair of a base main has moved past is just as moot, but
  # only the "base not known healthy" block was recognised, so it waited for
  # the stale main repair forever.
  it "cancels a queued CI repair held behind a main repair once its base is superseded" do
    result = run_scenario("superseded_ci_repair_behind_main_repair_resolves")

    expect(result).to be_success
    workflow = Job.find(result.job_ids.first).workflows.find_by!(trigger_kind: "ci_failure")
    expect(workflow).to be_cancelled
    expect(workflow.artifact("cancelled_reason")).to eq(WorkUnits::Gates::CiRepairSafety::SUPERSEDED_BASE_REASON)
    expect(result.events.join("\n")).to include("cancel_superseded_ci_repair")
  end

  it "cancels a CI repair blocked on a superseded base instead of waiting forever" do
    result = run_scenario("superseded_ci_repair_base_resolves")

    expect(result).to be_success
    job = Job.find(result.job_ids.first)
    workflow = job.workflows.find_by!(trigger_kind: "ci_failure")
    expect(workflow).to be_cancelled
    expect(workflow.artifact("cancelled_reason")).to eq(WorkUnits::Gates::CiRepairSafety::SUPERSEDED_BASE_REASON)
    expect(workflow.work_unit).to be_cancelled
    expect(workflow.work_unit.preemption_reason).to eq(WorkUnits::Gates::CiRepairSafety::SUPERSEDED_BASE_REASON)
    expect(result.events.join("\n")).to include("cancel_superseded_ci_repair")
  end

  {
    "queued_step_without_run" => "queued_step_without_run",
    "codex_overload_initial_retries" => "auto retry",
    # The dispatcher reruns a step whose worker died in place.
    "worker_died_retries_once" => "implement -> worker_died",
    "zombie_terminal_unit_orphaned_run" => "running_run_without_live_worker_evidence",
    "closed_job_active_work_unit" => "closed_job_active_runtime_work",
    "running_step_with_terminal_run" => "running_step_with_terminal_runs",
    "queued_step_with_terminal_run" => "running_step_with_terminal_runs",
    "active_run_on_terminal_step" => "active_run_on_terminal_step",
    "terminal_workflow_active_descendants" => "cleanup_blocked_by_active_descendants",
    "cancelled_retry_until_barrier_blocks_tail" => "cancelled_retry_until_barrier_blocking_tail",
    "manual_grade_loop_restart_ignores_superseded_failures" => "grader_collect -> success",
    "requested_intent_without_active_unit" => "requested_work_intent_without_active_unit",
    "failed_unit_running_workflow_queued_tail" => "queued_step_without_run",
    "queued_workflow_without_first_run" => "queued_workflow_without_first_run"
  }.each do |scenario, expected_event|
    it "recovers #{scenario}" do
      result = run_scenario(scenario)

      expect(result).to be_success
      expect(result.events.join("\n")).to include(expected_event)
    end
  end

  it "restarts a Step stranded by a crash between its reopen and its Run" do
    result = run_scenario("crash_after_reopen_restarts_stranded_step")
    events = result.events.join("\n")

    expect(result).to be_success
    expect(events).to include("crashed after reopening implement Step")
    expect(events).to include("queued_step_without_run")
  end

  {
    "terminal_work_unit_active_lock" => [ "terminal_work_unit_active_locks", "satisfied" ],
    "active_work_unit_without_workflow" => [ "active_work_unit_without_workflow", "requested" ],
    "succeeded_unit_unsatisfied_intent" => [ "succeeded_work_unit_unsatisfied_intent", "satisfied" ],
    "failed_unit_unfailed_intent" => [ "failed_work_unit_unfailed_intent", "failed" ],
    "waiting_intent_with_active_unit" => [ "waiting_work_intent_with_active_unit", "requested" ],
    "superseded_unit_uncancelled_intent" => [ "superseded_work_unit_uncancelled_intent", "cancelled" ]
  }.each do |scenario, (expected_event, expected_intent_state)|
    it "repairs #{scenario}" do
      result = run_scenario(scenario)

      expect(result).to be_success
      expect(result.events.join("\n")).to include(expected_event)
      expect(WorkIntent.find(result.work_intent_ids.first).state).to eq(expected_intent_state)
    end
  end

  omitted_fixture_names = SCENARIO_FIXTURE_ROOT.children
    .select { |path| path.file? && path.extname.in?(%w[.yml .yaml]) }
    .map { |path| path.basename(path.extname).to_s }
    .sort - SCENARIOS_WITH_SPECIFIC_ASSERTIONS

  omitted_fixture_names.each do |scenario|
    it "satisfies the YAML contract for #{scenario}" do
      result = run_scenario(scenario)

      expect(expected_statuses_for(scenario)).to include(result.status), <<~MESSAGE
        expected #{scenario} to finish in a declared status, got #{result.status}
        events:
        #{result.events.last(20).join("\n")}
        stuck:
        #{result.stuck_reasons.join("\n")}
        waiting:
        #{result.wait_reasons.join("\n")}
      MESSAGE
    end
  end
end
