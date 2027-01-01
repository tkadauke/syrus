require "rails_helper"

RSpec.describe WorkEngine::Reconciler, :ci_only do
  include ActiveJob::TestHelper
  include HeavySortStatements

  # Measure the reads made by the public predicate so the checks follow changes
  # to its query shape and ignore unrelated queries in the reconciliation pass.
  def read_counts
    reads = []
    observer = lambda do |*, payload|
      next if payload[:name] == "SCHEMA" || payload[:cached]

      reads << payload[:sql] if payload[:sql].match?(/\ASELECT/i)
    end
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { yield }
    reads.tally
  end

  def expect_no_repeated_reads(baseline, actual)
    expect(baseline).not_to be_empty
    repeated = baseline.select { |sql, count| actual.fetch(sql, 0) > count }
    expect(repeated).to be_empty, "Repeated predicate reads: #{actual.slice(*repeated.keys)}"
  end

  describe "live descendant snapshot" do
    it "reuses the database-backed answer across classifiers" do
      workflow.update_columns(state: "running", started_at: 1.hour.ago)
      step.update_columns(state: "running")
      run.update_columns(state: "running", started_at: 1.hour.ago, last_heartbeat_at: Time.current)
      workflow.steps.create!(position: 100, kind: "implement", state: "failed")
      # Both the orphaned failure and missing workspace checks need the same
      # live Run. The reconciler reads it its own way rather than through
      # Workflow#live_descendants?, so the baseline is every read of a pass
      # that finds only the orphaned failure; the pass that also finds the
      # missing workspace must not read any of them again.
      expect(workflow.live_descendants?).to be(true)
      baseline = read_counts { reconcile(workflow_id: workflow.id) }.select { |sql, _| sql.match?(/\bruns\b/) }
      allow(File).to receive(:directory?).and_call_original
      allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

      result = nil
      reads = read_counts { result = reconcile(workflow_id: workflow.id) }

      expect(result.issue_kinds).to include("workspace_missing")
      expect(result.issue_kinds).not_to include("running_workflow_with_failed_step")
      expect_no_repeated_reads(baseline, reads)
    end
  end

  let(:job) { Factories.job(agent_provider: "claude") }
  let(:workflow) { job.latest_workflow }
  let(:step) { workflow.first_step }
  let(:run) { step.runs.first }

  around do |example|
    clear_enqueued_jobs
    clear_performed_jobs
    example.run
    clear_enqueued_jobs
    clear_performed_jobs
    remove_materialized_workflow_workspaces
  end

  # `workflows.artifacts` no longer exists; artifact fixtures go through the
  # side table while the remaining columns are written directly.
  def update_columns_with_artifacts(record, attrs)
    attrs = attrs.dup
    artifacts = attrs.delete(:artifacts)
    record.update_columns(attrs) if attrs.any?
    record.artifacts = artifacts
    record.save!
  end

  def reconcile(**attrs)
    materialize_workflow_workspaces
    described_class.call(source: "spec", **attrs)
  end

  def reconcile_and_execute(**attrs)
    materialize_workflow_workspaces
    described_class.call(source: "spec", execute_repairs: true, **attrs)
  end

  # Most examples model persisted workflow state rather than worker-local
  # filesystem loss. Materialize that ordinary baseline only when invoking the
  # reconciler so the suite does not partial-double File.directory? globally.
  # Missing-workspace examples explicitly stub their workflow path to false.
  def materialize_workflow_workspaces
    Workflow.find_each do |workflow|
      path = WorkflowWorkspace.path_for(workflow)
      next if path.exist?

      FileUtils.mkdir_p(path)
      (@materialized_workspace_paths ||= []) << path
    end
  end

  # The database rolls back after each example but these directories do not,
  # and Workflow ids are reused: a later example's simulation then found a
  # "pre-existing workspace" for its own Workflow and refused to run, so the
  # suite failed depending on order.
  def remove_materialized_workflow_workspaces
    Array(@materialized_workspace_paths).each { |path| FileUtils.rm_rf(path) }
    @materialized_workspace_paths = nil
  end

  it "records an explicit failure when only cancelled steps remain runnable" do
    workflow.steps.delete_all
    workflow.update!(
      state: "running",
      started_at: (described_class::ORPHAN_RUN_GRACE_PERIOD * 2).ago
    )
    completed = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
    cancelled = workflow.steps.create!(
      kind: "pr_open",
      position: 1,
      state: "cancelled",
      cancellation_reason: "upstream_step_cancelled"
    )
    completed.update!(next_step: cancelled)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_without_active_descendants)).to be_present
    expect(workflow.reload).to be_failed
    expect(workflow.failure_reason).to eq("no_runnable_steps_after_cancellation")
    expect(workflow.artifact("no_runnable_steps_after_cancellation"))
      .to eq("cancelled_step_ids" => [ cancelled.id ])
  end

  # The grace period counted from the Workflow's start, so a Workflow that had
  # been running for hours was flagged in the seconds between its last Run
  # finishing and the dispatcher finishing the Workflow -- in production the
  # repair raced the dispatcher and finished the Workflow itself. Nothing is
  # stranded until the last Run has been finished for the grace period too.
  it "does not flag a running Workflow whose last Run only just finished" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 3.hours.ago)
    last = workflow.steps.create!(kind: "pr_open", position: 0, state: "succeeded", finished_at: 2.seconds.ago)
    Run.create!(job:, step: last, trigger_kind: "initial", agent_provider: job.agent_provider, state: "succeeded", finished_at: 2.seconds.ago)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_without_active_descendants)).to be_nil
  end

  it "flags a running Workflow whose last Run finished beyond the grace period" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 3.hours.ago)
    finished_at = (described_class::ORPHAN_RUN_GRACE_PERIOD * 2).ago
    last = workflow.steps.create!(kind: "pr_open", position: 0, state: "succeeded", finished_at:)
    Run.create!(job:, step: last, trigger_kind: "initial", agent_provider: job.agent_provider, state: "succeeded", finished_at:)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_without_active_descendants)).to be_present
  end

  it "cancels a persisted queued downstream Run while a required review barrier is unresolved" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 2.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "adversarial_review",
      "verdict_artifact" => "adversarial_review_iterations",
      "exit_verdicts" => %w[approved skipped],
      "required" => true
    } ])
    implement = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
    implement.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b")
    workflow.steps.create!(kind: "adversarial_review", position: 1, state: "running",
      details: { "reviewed_head_sha" => "head-b", "required" => true })
    tail = workflow.steps.create!(kind: "pr_open", position: 2)
    unsafe_run = tail.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "queued")

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_run_before_required_review_barrier)).to be_present
    expect(unsafe_run.reload).to be_cancelled
    expect(workflow.reload.artifact("review_head_barrier_block")).to include(
      "code" => "required_review_head_unresolved",
      "recovered_by" => "work_engine_reconciler"
    )
  end

  # Required reviews of a new HEAD are created when the dispatcher advances
  # from the mutation Step that produced it
  # (ImmutableReviewHeadBarrier.refresh_required_reviews!). If that advance is
  # lost, the barrier holds every later Step; the reconciler must still get a
  # review of the new HEAD materialized and started rather than resume the
  # held Step into the barrier (M92).
  it "rematerializes the required review a lost advance never created instead of resuming into the barrier" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 10.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "adversarial_review",
      "verdict_artifact" => "adversarial_review_iterations",
      "exit_verdicts" => %w[approved skipped],
      "required" => true
    } ])
    review = workflow.steps.create!(kind: "adversarial_review", position: 0, state: "succeeded", finished_at: 9.minutes.ago,
      loop_id: "adversarial", iteration: 1, details: { "reviewed_head_sha" => "head-a", "required" => true })
    review.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", finished_at: 9.minutes.ago)
    repair = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded", finished_at: 8.minutes.ago,
      depends_on_ids: [ review.id ])
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b",
      finished_at: 8.minutes.ago)
    tail = workflow.steps.create!(kind: "pr_open", position: 2, state: "queued", depends_on_ids: [ repair.id ])
    tail.update_columns(created_at: 7.minutes.ago)
    review.update!(next_step: repair)
    repair.update!(next_step: tail)
    expect(Workflows::ImmutableReviewHeadBarrier.satisfied_for?(tail)).to be(false)

    reconcile_and_execute(workflow_id: workflow.id)

    rematerialized = workflow.reload.steps.where(kind: "adversarial_review").where.not(id: review.id).sole
    expect(rematerialized.details).to include("reviewed_head_sha" => "head-b", "review_barrier_rematerialized" => true)
    expect(rematerialized.runs).to exist
    expect(tail.reload.runs).to be_empty
  end

  # The barrier is not an edge: a Step can have its own upstream settled while
  # a required review of the current HEAD is still running elsewhere in the
  # Workflow. Resuming it can only be refused by create_run_and_enqueue's
  # barrier check, and the review's own end re-dispatches it, so the
  # reconciler must not plan that resume every pass.
  it "does not plan resuming a Step the review barrier is holding while the review runs" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 10.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "adversarial_review",
      "verdict_artifact" => "adversarial_review_iterations",
      "exit_verdicts" => %w[approved skipped],
      "required" => true
    } ])
    repair = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded", finished_at: 8.minutes.ago)
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b",
      finished_at: 8.minutes.ago)
    review = workflow.steps.create!(kind: "adversarial_review", position: 1, state: "running", loop_id: "adversarial",
      iteration: 2, details: { "reviewed_head_sha" => "head-b", "required" => true })
    review.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", started_at: 7.minutes.ago,
      last_heartbeat_at: Time.current)
    tail = workflow.steps.create!(kind: "pr_open", position: 2, state: "queued", depends_on_ids: [ repair.id ])
    tail.update_columns(created_at: 7.minutes.ago)
    repair.update!(next_step: review)
    review.update!(next_step: tail)
    expect(Workflows::ImmutableReviewHeadBarrier.satisfied_for?(tail)).to be(false)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_blank
  end

  # The barrier cancels a queued downstream Run without cascading to its Step
  # (ImmutableReviewHeadBarrier.cancel_run_without_cascade!): the Step stays
  # queued and waits for the review of the new HEAD. Reconciling it from that
  # cancelled Run would cancel a Step the domain keeps on purpose.
  it "leaves a Step whose Run the review barrier cancelled waiting for the review" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 10.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "adversarial_review",
      "verdict_artifact" => "adversarial_review_iterations",
      "exit_verdicts" => %w[approved skipped],
      "required" => true
    } ])
    repair = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded", finished_at: 8.minutes.ago)
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b",
      finished_at: 8.minutes.ago)
    review = workflow.steps.create!(kind: "adversarial_review", position: 1, state: "running", loop_id: "adversarial",
      iteration: 2, details: { "reviewed_head_sha" => "head-b", "required" => true })
    review.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", started_at: 7.minutes.ago,
      last_heartbeat_at: Time.current)
    tail = workflow.steps.create!(kind: "pr_open", position: 2, state: "queued", depends_on_ids: [ repair.id ])
    tail.update_columns(created_at: 7.minutes.ago)
    unsafe = tail.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "queued")
    Workflows::ImmutableReviewHeadBarrier.cancel_run_without_cascade!(unsafe)
    unsafe.update_columns(finished_at: 6.minutes.ago)
    repair.update!(next_step: review)
    review.update!(next_step: tail)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_blank
    expect(tail.reload).to be_queued
  end

  # L33: the same barrier-cancelled Step, but the advance that should have
  # created the review of the new HEAD was lost (M92's case). The Step must not
  # be reconciled to cancelled from the barrier's cancellation; the review is
  # rematerialized instead, as for a Step with no Run at all.
  it "rematerializes the lost review instead of cancelling a Step the barrier holds" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 10.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "adversarial_review",
      "verdict_artifact" => "adversarial_review_iterations",
      "exit_verdicts" => %w[approved skipped],
      "required" => true
    } ])
    review = workflow.steps.create!(kind: "adversarial_review", position: 0, state: "succeeded", finished_at: 9.minutes.ago,
      loop_id: "adversarial", iteration: 1, details: { "reviewed_head_sha" => "head-a", "required" => true })
    review.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", finished_at: 9.minutes.ago)
    repair = workflow.steps.create!(kind: "implement", position: 1, state: "succeeded", finished_at: 8.minutes.ago,
      depends_on_ids: [ review.id ])
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b",
      finished_at: 8.minutes.ago)
    tail = workflow.steps.create!(kind: "pr_open", position: 2, state: "queued", depends_on_ids: [ repair.id ])
    tail.update_columns(created_at: 7.minutes.ago)
    unsafe = tail.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "queued")
    Workflows::ImmutableReviewHeadBarrier.cancel_run_without_cascade!(unsafe)
    unsafe.update_columns(finished_at: 6.minutes.ago)
    review.update!(next_step: repair)
    repair.update!(next_step: tail)

    reconcile_and_execute(workflow_id: workflow.id)

    expect(tail.reload).to be_queued
    rematerialized = workflow.reload.steps.where(kind: "adversarial_review").where.not(id: review.id)
    expect(rematerialized).to exist
  end

  # A provider routing rule can hold a later Step of a running Workflow
  # (HoldAdmission). The hold blocks no WorkUnit, and in manual mode nothing
  # re-evaluates it: its release forces the admission. Resuming the Step
  # before that can only come back blocked by the hold.
  it "does not plan resuming a Step a provider routing hold is holding" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 10.minutes.ago)
    implement = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded", finished_at: 8.minutes.ago)
    implement.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", finished_at: 8.minutes.ago)
    held = workflow.steps.create!(kind: "adversarial_review", position: 1, state: "queued", depends_on_ids: [ implement.id ])
    held.update_columns(created_at: 7.minutes.ago)
    implement.update!(next_step: held)
    rule = ProviderRoutingRule.create!(scope_type: "job", scope_id: job.id, task_key: "adversarial_review", candidates: [],
                                       action: { type: "hold", reason: "Approval required" })
    ProviderRoutingHold.create!(workflow: workflow, step: held, provider_routing_rule: rule, resumption_mode: "manual",
                                reason: "Approval required", condition_evidence: { "matched" => true },
                                matched_scope: { "source_scope" => "job", "source_id" => job.id })

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_blank
  end

  it "fails closed with typed evidence when unsafe downstream work already started" do
    workflow.steps.delete_all
    workflow.update!(state: "running", started_at: 2.minutes.ago)
    workflow.set_artifact!("review_gate_contributions", [ {
      "step_kind" => "security_review",
      "verdict_artifact" => "security_review_iterations",
      "required" => true
    } ])
    implement = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
    implement.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "head-b")
    tail = workflow.steps.create!(kind: "pr_open", position: 1, state: "running")
    unsafe_run = tail.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running",
      started_at: 1.minute.ago)

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :running_run_before_required_review_barrier)

    expect(issue).to be_present
    expect(issue.safe_to_auto_repair).to be(false)
    expect(issue.evidence).to include("barrier_code" => "required_review_head_unresolved")
    expect(unsafe_run.reload).to be_running
  end

  it "flags an agent-blocked workflow only after the stale threshold" do
    workflow.update!(state: "blocked", finished_at: 25.hours.ago)
    workflow.set_artifact!("cannot_proceed", { "reason" => "required binary is missing" })

    stale = reconcile(workflow_id: workflow.id)
    expect(stale.issues.map(&:kind)).to include("stale_agent_blocked_workflow")

    workflow.update!(finished_at: 23.hours.ago)
    fresh = reconcile(workflow_id: workflow.id)
    expect(fresh.issues.map(&:kind)).not_to include("stale_agent_blocked_workflow")
  end

  # Regression: an implement agent stopped for a missing prerequisite, the
  # prerequisite was filed as a dependency, and the blocked Workflow then
  # waited for an operator after that dependency had landed.
  describe "an agent-blocked workflow whose added dependencies are satisfied" do
    let(:blocker) { Factories.job_record(user: job.user, repository: job.repository, state: "implemented", issue_number: 321) }

    before do
      workflow.update!(state: "blocked", finished_at: 2.hours.ago)
      workflow.set_artifact!("cannot_proceed", { "reason" => "Prerequisite not met" })
      step.update_columns(state: "blocked")
      run.update_columns(state: "blocked", finished_at: 2.hours.ago)
    end

    it "retries the workflow once the dependency added after the block is satisfied" do
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_at: 1.hour.ago)
      blocker.update_columns(state: "closed", closure_reason: "pr_merged")

      result = reconcile_and_execute(workflow_id: workflow.id)

      expect(kind(result, :agent_blocked_workflow_dependencies_satisfied)).to be_present
      replacement = job.workflows.where(trigger_kind: "retry").sole
      expect(replacement.artifact("blocked_workflow_id")).to eq(workflow.id)
      expect(replacement.work_unit).to be_present
    end

    it "respects runaway protection when a newly satisfied dependency would trigger an automatic retry" do
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_at: 1.hour.ago)
      blocker.update_columns(state: "closed", closure_reason: "pr_merged")
      job.update!(runaway_protection: "too_many_workflows", runaway_protection_at: Time.current)

      result = reconcile_and_execute(workflow_id: workflow.id)

      expect(result.repair_executions).to include(repair_execution(:retry_agent_blocked_workflow, workflow, status: "skipped"))
      expect(job.reload.runaway_protection).to eq("too_many_workflows")
      expect(job.workflows.where(trigger_kind: "retry")).to be_empty
    end

    it "waits while the added dependency is unfinished" do
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_at: 1.hour.ago)

      expect(kind(reconcile(workflow_id: workflow.id), :agent_blocked_workflow_dependencies_satisfied)).to be_nil
    end

    it "ignores dependencies that already existed when the agent blocked" do
      JobDependency.create!(job: job, depends_on_job: blocker, source: "manual", created_at: 3.hours.ago)
      blocker.update_columns(state: "closed", closure_reason: "pr_merged")

      expect(kind(reconcile(workflow_id: workflow.id), :agent_blocked_workflow_dependencies_satisfied)).to be_nil
    end
  end

  # A reconcile pass must never ask the database to sort rows that carry a
  # large text or JSON column. Steps carry a JSON details column that grader
  # steps fill with command output, Workflows a 16MB artifacts column, Runs two
  # 16MB agent diffs; when the ORDER BY is not served by an index MySQL has to
  # fit those rows in its sort buffer, fails with "Out of sort memory", and
  # takes the whole pass -- every repair, and the stuck-items watchlist that
  # shares this path -- down with it. Preloading a Workflow's steps across an
  # IN list of workflow ids did exactly that in production.
  #
  # Ordering a single workflow's steps is fine: workflow_id equality plus the
  # (workflow_id, position) index is served without a sort. The multi-id IN
  # list is what cannot be.
  it "reconciles without sorting wide rows across an id list" do
    # Several Jobs, so the latest-workflow lookup batches their ids into an IN
    # list. With one Job it emits `workflow_id = ?`, which the index serves and
    # which would hide the regression entirely.
    [ job, Factories.job(issue_number: 101), Factories.job(issue_number: 102) ].each do |owning_job|
      attempt = Workflow.create!(
        job: owning_job,
        user: owning_job.user,
        trigger_kind: "retry",
        agent_provider: owning_job.agent_provider,
        state: "failed",
        finished_at: 2.minutes.ago
      )
      attempt.steps.create!(
        kind: "grader",
        position: 0,
        state: "failed",
        finished_at: 2.minutes.ago,
        details: { "output" => "x" * 2_048 }
      )
    end

    offenders = wide_row_sort_statements { reconcile }

    expect(offenders).to be_empty
  end

  it "does not reload every Job while checking active runtime work" do
    scoped_jobs = [ job, Factories.job(issue_number: 103), Factories.job(issue_number: 104) ]
    scoped_jobs.each do |owning_job|
      owning_job.latest_workflow.update!(state: "failed", finished_at: 2.minutes.ago)
    end

    statements = []
    subscriber = lambda do |*, payload|
      statements << payload[:sql] unless payload[:cached] || payload[:name] == "SCHEMA"
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { reconcile }

    individual_job_loads = statements.grep(
      /SELECT [`"]jobs[`"]\.\* FROM [`"]jobs[`"] WHERE [`"]jobs[`"]\.[`"]id[`"] =/i
    )
    expect(individual_job_loads.size).to be <= scoped_jobs.size
  end

  it "loads latest Run completion times without extra queries as the workflow batch grows" do
    scoped_jobs = [ job, Factories.job(issue_number: 103), Factories.job(issue_number: 104) ]
    scoped_jobs.each do |owning_job|
      owning_workflow = owning_job.latest_workflow
      owning_workflow.update_columns(state: "running", started_at: 3.hours.ago)
      owning_workflow.runs.update_all(state: "succeeded", finished_at: 2.hours.ago)
      owning_workflow.steps.update_all(state: "succeeded", finished_at: 2.hours.ago)
    end

    completion_time_queries = []
    subscriber = lambda do |*, payload|
      sql = payload[:sql].to_s
      completion_time_queries << sql if sql.match?(/MAX\(.+finished_at/i) && sql.match?(/FROM [`"]runs[`"]/i)
    end

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { reconcile }

    expect(completion_time_queries).not_to be_empty
    batched_reads = completion_time_queries.size
    completion_time_queries.clear
    extra = Factories.job(issue_number: 105).latest_workflow
    extra.update_columns(state: "running", started_at: 3.hours.ago)
    extra.runs.update_all(state: "succeeded", finished_at: 2.hours.ago)
    extra.steps.update_all(state: "succeeded", finished_at: 2.hours.ago)

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { reconcile }

    expect(completion_time_queries.size).to eq(batched_reads)
  end

  # Regression: finding a queued Step's latest retry_until barrier selected the
  # loop's whole steps rows ordered by position. With loop_id in the WHERE no
  # index serves that order, grader output in `details` filled the sort
  # buffer, and the reconciler raised `Out of sort memory` on every pass.
  it "looks up retry_until barriers without sorting whole step rows" do
    loop_id = SecureRandom.uuid
    loop_workflow = Workflow.create!(job: job, user: job.user, trigger_kind: "merge_train",
      agent_provider: job.agent_provider, state: "running", started_at: 10.minutes.ago)
    grader = loop_workflow.steps.create!(kind: "grader", position: 0, state: "failed", loop_id: loop_id,
      finished_at: 5.minutes.ago, details: { "output" => "x" * 2_048 })
    collect = loop_workflow.steps.create!(kind: "grader_collect", position: 1, state: "cancelled", loop_id: loop_id,
      finished_at: 5.minutes.ago)
    push = loop_workflow.steps.create!(kind: "push", position: 2, state: "queued",
      created_at: described_class::ORPHAN_RUN_GRACE_PERIOD.ago - 1.minute)
    grader.update!(next_step: collect)
    collect.update!(next_step: push)

    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
    begin
      reconcile
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    whole_row_loop_sorts = statements.select do |sql|
      sql.match?(/select\s+[`"]?steps[`"]?\.\*/i) && sql.match?(/\border by\b/i) && sql.match?(/[`"]?loop_id[`"]?\s*=/i)
    end
    expect(whole_row_loop_sorts).to be_empty
  end

  def kind(result, name)
    result.issues.find { |issue| issue.kind == name.to_s }
  end

  def repair_execution(action, target, status: "applied")
    have_attributes(action: action.to_s, target_type: target.class.name, target_id: target.id, status:, message: be_present)
  end

  def plan(result, action)
    result.repair_plans.find { |repair_plan| repair_plan.action == action.to_s }
  end

  it "includes WorkUnit ownership details in workflow issue evidence" do
    workflow.update_columns(state: "failed", started_at: 1.hour.ago, finished_at: 55.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 1.hour.ago, finished_at: 55.minutes.ago)
    run.update_columns(state: "running", started_at: 1.hour.ago, last_heartbeat_at: 1.hour.ago)
    unit = attach_work_unit(
      workflow,
      state: "running",
      blocked_reason: nil,
      blocked_details: { "source" => "spec" }
    )
    workflow.association(:work_unit).reset

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :cleanup_blocked_by_active_descendants)

    expect(issue.evidence).to include(
      "work_intent_id" => unit.work_intent_id,
      "work_intent_kind" => "initial",
      "work_intent_state" => "requested",
      "work_unit_id" => unit.id,
      "work_unit_kind" => "initial",
      "work_unit_state" => "running",
      "work_unit_member_job_ids" => [ job.id ],
      "work_unit_active_lock_keys" => [ "job:#{job.id}" ]
    )
  end

  def attach_work_unit(workflow, kind: workflow.trigger_kind, state: "blocked", blocked_reason: nil, blocked_until: nil, blocked_details: {}, **options)
    WorkUnitsSpecHelpers.instance_method(:attach_work_unit).bind_call(
      self,
      workflow,
      kind: kind,
      state: state,
      blocked_reason: blocked_reason,
      blocked_until: blocked_until,
      blocked_details: blocked_details,
      **options
    )
  end

  def failed_workflow_attempt_with_diagnostic(job:, finished_at:, trigger_kind: "retry", step_kind: "grader_fanout", error_class: "NoMethodError", error_message: "undefined method 'id' for an instance of Hash", app_revision: "pre-fix-sha", backtrace: "app/services/target_health_reuse.rb:42:in `block in health_records'\napp/services/steps/grader_fanout.rb:100:in `perform'")
    workflow = Workflow.create!(
      job: job,
      user: job.user,
      trigger_kind: trigger_kind,
      agent_provider: job.agent_provider,
      state: "failed",
      finished_at: finished_at,
      cleaned_up_at: nil
    )
    step = workflow.steps.create!(kind: step_kind, position: 0, state: "failed", finished_at: finished_at)
    run = step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: trigger_kind,
      agent_provider: job.agent_provider,
      state: "failed",
      finished_at: finished_at
    )
    RunDiagnostic.create!(
      run: run,
      error_class: error_class,
      error_message: error_message,
      error_backtrace: backtrace,
      environment_snapshot: { "GIT_SHA" => app_revision }
    )

    [ workflow, step, run ]
  end

  def solid_queue_run_job(run, claimed: false, failed: false, ready: false, run_at: nil, queue_name: "runs", error: "worker process failed", process_id: nil, created_at: 10.minutes.ago)
    ensure_solid_queue_test_tables!
    queue_job = SolidQueue::Job.create!(
      class_name: "RunJob",
      queue_name: queue_name,
      priority: 10,
      arguments: { "arguments" => [ run.id ] },
      scheduled_at: run_at,
      created_at: created_at,
      updated_at: created_at
    )
    if ready
      SolidQueue::ReadyExecution.create!(
        job: queue_job,
        priority: queue_job.priority,
        queue_name: queue_job.queue_name,
        created_at: created_at
      )
    end
    if run_at
      SolidQueue::ScheduledExecution.create!(
        job: queue_job,
        priority: queue_job.priority,
        queue_name: queue_job.queue_name,
        scheduled_at: run_at,
        created_at: created_at
      )
    end
    if claimed
      process_id ||= SolidQueue::Process.create!(
        hostname: "worker-1",
        kind: "worker",
        last_heartbeat_at: created_at,
        metadata: {},
        name: "worker-1:1",
        pid: 123,
        created_at: created_at
      ).id
      SolidQueue::ClaimedExecution.create!(
        job: queue_job,
        process_id: process_id,
        created_at: created_at
      )
    end
    SolidQueue::FailedExecution.create!(job: queue_job, error: error, created_at: created_at) if failed
    queue_job
  end

  def live_worker_queue!(queue_name, hostname: "worker-live")
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: hostname,
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => [ queue_name, "runs" ] },
      name: "#{hostname}:1",
      pid: 321,
      created_at: Time.current
    )
  end

  def assert_reconcile_idempotent!(step_kind:, provider:, classification:, reason:, expected_action:)
    failed_at = Time.current
    job.user.update_columns(agent_provider: provider)
    job.update_columns(state: "failed")
    workflow.update_columns(
      trigger_kind: "main_branch_repair",
      state: "failed",
      agent_provider: provider,
      finished_at: failed_at,
      cleaned_up_at: failed_at
    )
    step.update_columns(kind: step_kind, state: "failed", finished_at: failed_at)
    run.update_columns(
      state: "failed",
      agent_provider: provider,
      agent_outcome: classification,
      finished_at: failed_at
    )
    RunFailureClassification.create!(
      run: run,
      classification: classification,
      retryable: true,
      confidence: 0.9,
      reason: reason,
      classified_at: failed_at
    )

    result = reconcile_and_execute(run_id: run.id)
    if expected_action.in?(%i[retry_workflow retry_failed_step])
      retry_kind = expected_action == :retry_failed_step ? "failed_step" : "retry_workflow"
      first_attempt = AutoRetryAttempt.find_by!(
        workflow:, retry_kind:, failure_classification: classification
      )
      first_attempt.update!(performed_at: failed_at + 1.second)
    end
    3.times { reconcile_and_execute(run_id: run.id) }

    if expected_action.in?(%i[retry_workflow retry_failed_step])
      retry_kind = expected_action == :retry_failed_step ? "failed_step" : "retry_workflow"
      expect(plan(result, expected_action)).to have_attributes(auto_executable: true)
      expect(AutoRetryAttempt.where(workflow:, retry_kind:).count).to eq(1)
    else
      expect(plan(result, :operator_review_retryable_failure)).to have_attributes(auto_executable: false)
      expect(AutoRetryAttempt.where(workflow: workflow)).to be_empty
    end
  end

  def ready_main_repair_job!(repository)
    repair_job = Factories.job_record(
      user: repository.user,
      repository: repository,
      kind: "direct",
      issue_number: nil,
      issue_title: MainHealthChangedService::FIX_MAIN_TITLE,
      issue_body: "Restore main.",
      pr_number: 2460,
      priority: "urgent",
      state: "implemented",
      approved_at: 1.minute.ago,
      github_mergeable_state: "clean",
      mergeability_checked_at: Time.current
    )
    repair_job.approve!(via: "operator")
    repair_job
  end

  def active_work_unit_for(job, kind: "initial")
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: "running",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    unit
  end

  before do
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  after do
    clear_solid_queue_test_tables! if ActiveRecord::Base.connection.table_exists?(:solid_queue_jobs)
  end

  it "returns a structured result and snapshot without mutating state" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    # Solid Queue tables are not part of the test database contract, and this
    # example asserts the reconciler tolerates them being unreadable. Create
    # them first: installing the stub resolves `SolidQueue::Job.where`, which
    # needs the table to exist, so without this the example passes only when
    # an earlier spec file happened to create them.
    ensure_solid_queue_test_tables!
    allow(SolidQueue::Job).to receive(:where).and_raise(ActiveRecord::StatementInvalid, "missing table")

    result = reconcile(run_id: run.id)

    expect(result).to be_a(described_class::Result)
    expect(result.snapshot.run_ids).to include(run.id)
    expect(result.snapshot.solid_queue_available).to eq(false)
    expect(result.repair_plans).to eq([])
    expect(run.reload.state).to eq("queued")
  end

  it "does not classify an old backlogged job as stuck solely by age" do
    backlogged = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "backlog",
      updated_at: 14.days.ago
    )

    result = reconcile(job_id: backlogged.id)

    expect(result.issues).to be_empty
  end

  it "does not load every historical failed workflow during global reconciliation" do
    old_failed_workflow_ids = 3.times.map do |index|
      failed_workflow = Workflow.create!(
        job: job,
        trigger_kind: "ci_failure",
        agent_provider: job.agent_provider,
        state: "failed",
        started_at: 3.hours.ago + index.minutes,
        finished_at: 2.hours.ago + index.minutes,
        chain_template: []
      )
      failed_step = failed_workflow.steps.create!(kind: "grader_collect", position: 1, state: "failed")
      failed_step.runs.create!(
        job: job,
        trigger_kind: "ci_failure",
        agent_provider: job.agent_provider,
        state: "failed"
      )
      failed_workflow.id
    end
    fresh_workflow = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      agent_provider: job.agent_provider,
      state: "queued",
      chain_template: []
    )
    attach_work_unit(fresh_workflow, kind: "retry")
    fresh_step = fresh_workflow.steps.create!(kind: "prepare", position: 1, state: "queued")
    fresh_step.runs.create!(
      job: job,
      trigger_kind: "retry",
      agent_provider: job.agent_provider,
      state: "queued"
    )

    result = reconcile

    expect(result.snapshot.workflow_ids).to include(fresh_workflow.id)
    expect(result.snapshot.workflow_ids & old_failed_workflow_ids).to be_empty
  end

  it "classifies a queued Run with no SolidQueue claim" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_without_queue_claim)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.affected_ids[:run_ids]).to eq([ run.id ])
    expect(issue.evidence["solid_queue_state"]).to eq("missing")
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      execution_steps: [ "Run#reenqueue!" ]
    )
  end

  it "classifies a queued retry Run inside a running Workflow that has previous Runs" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "failed", finished_at: 6.minutes.ago)
    retry_run = step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    clear_solid_queue_test_tables!
    workflow.update_columns(state: "running", started_at: 6.minutes.ago)
    step.update_columns(state: "queued")

    result = reconcile(workflow_id: workflow.id)
    issue = result.issues.find do |candidate|
      candidate.kind == "queued_run_without_queue_claim" &&
        candidate.affected_ids[:run_ids] == [ retry_run.id ]
    end

    expect(issue).to be_present
    expect(issue.safe_to_auto_repair).to eq(true)
    expect(plan(result, :reenqueue_run)).to have_attributes(target_id: retry_run.id)
  end

  it "classifies a queued Run ready on a dead storage-affinity resume queue" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-dead")
    solid_queue_run_job(run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_on_dead_resume_queue)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.evidence["solid_queue_state"]).to eq("dead_resume_queue")
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id
    )
  end

  it "classifies a queued Run ready on a dead hostname-specific worker queue" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: "gone")
    solid_queue_run_job(run, ready: true, queue_name: "worker-gone", created_at: 5.minutes.ago)

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_on_dead_resume_queue)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(plan(result, :reenqueue_run)).to have_attributes(target_id: run.id)
  end

  it "automatically reroutes a queued Run from a dead affinity queue once and preserves the logical Run" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(
      state: "running",
      started_at: 5.minutes.ago,
      worker_hostname: "gone",
      worker_storage_key: "storage-dead"
    )
    old_queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)
    live_worker_queue!("runs")
    clear_enqueued_jobs

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.to have_enqueued_job(RunJob).with(run.id).once

    expect(result.repair_executions).to include(
      have_attributes(
        action: "reenqueue_run",
        status: "applied",
        target_id: run.id
      )
    )
    expect(workflow.reload).to have_attributes(worker_hostname: nil, worker_storage_key: nil)
    expect(run.reload).to have_attributes(id: run.id, state: "queued")
    expect(SolidQueue::Job.where(id: old_queue_job.id)).not_to exist

    clear_enqueued_jobs
    stale_plan = plan(result, :reenqueue_run)
    expect {
      second_execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute
      expect(second_execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    }.not_to have_enqueued_job(RunJob)
  end

  it "automatically removes a stranded affinity job when no workers are live" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-dead")
    old_queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)
    clear_enqueued_jobs

    result = reconcile_and_execute(run_id: run.id)

    expect(result.repair_executions).to include(
      have_attributes(action: "reenqueue_run", status: "applied", target_id: run.id)
    )
    expect(workflow.reload.worker_storage_key).to be_nil
    expect(SolidQueue::Job.where(id: old_queue_job.id)).not_to exist
    expect(enqueued_jobs.count { |queued| queued[:job] == RunJob && queued[:args] == [ run.id ] }).to eq(1)
  end

  # Regression: a grader Run routed to two worker queues whose pods both died
  # was detected every minute for nine hours, but the repair re-checked only
  # the first stranded job against the one queue RunQueueDiagnosis named (the
  # other one), skipped as "no longer stranded", and the Run never started.
  it "reroutes a queued Run stranded on several dead worker queues" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: "gone-a")
    first_job = solid_queue_run_job(run, ready: true, queue_name: "worker-gone-a", created_at: 6.minutes.ago)
    second_job = solid_queue_run_job(run, ready: true, queue_name: "worker-gone-b", created_at: 5.minutes.ago)
    live_worker_queue!("runs")
    clear_enqueued_jobs

    planned = reconcile(run_id: run.id)
    expect(kind(planned, :queued_run_on_dead_resume_queue).affected_ids[:solid_queue_job_ids])
      .to contain_exactly(first_job.id, second_job.id)

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.to have_enqueued_job(RunJob).with(run.id).once

    expect(result.repair_executions).to include(
      have_attributes(action: "reenqueue_run", status: "applied", target_id: run.id)
    )
    expect(SolidQueue::Job.where(id: [ first_job.id, second_job.id ])).not_to exist
    expect(workflow.reload.worker_hostname).to be_nil
  end

  # Regression: a pod replacement stranded distributed graders on the old
  # pod's worker queue. Rerouting them cleared the Workflow's workspace
  # affinity and marked its (intact) storage lost, so the next workspace step
  # ran inline wherever the last grader finished -- on a worker without the
  # workspace -- and the fix commits on the real workspace were lost.
  it "reroutes a stranded distributed grader without touching the Workflow's workspace affinity" do
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 100, state: "succeeded")
    grader = workflow.steps.create!(
      kind: "grader", position: 101, state: "queued",
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      depends_on_ids: [ fanout.id ],
      details: { "name" => "rspec", "command" => "bin/rspec", "required" => true }
    )
    grader_run = grader.runs.create!(job:, trigger_kind: workflow.trigger_kind, agent_provider: job.agent_provider,
                                     state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago,
      worker_hostname: "home-old", worker_storage_key: "storage-home")
    stranded = solid_queue_run_job(grader_run, ready: true, queue_name: "worker-home-old", created_at: 5.minutes.ago)
    live_worker_queue!("runs")
    clear_enqueued_jobs

    result = reconcile_and_execute(run_id: grader_run.id)

    expect(result.repair_executions).to include(
      have_attributes(action: "reenqueue_run", status: "applied", target_id: grader_run.id)
    )
    expect(SolidQueue::Job.where(id: stranded.id)).not_to exist
    expect(workflow.reload).to have_attributes(worker_hostname: "home-old", worker_storage_key: "storage-home")
    expect(workflow.workflow_workspace_events.where(event_type: "storage_lost")).not_to exist
    expect(enqueued_jobs.count { |queued| queued[:job] == RunJob && queued[:args] == [ grader_run.id ] }).to eq(1)
  end

  # A replaced pod's own worker queue dies with it, but node-local storage
  # outlives the pod: once the storage's resume queue is served again, the
  # workspace is there and the Run belongs back on it.
  it "routes a Run stranded on a replaced pod's queue back to its live workspace storage" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago,
      worker_hostname: "home-old", worker_storage_key: "storage-home")
    stranded = solid_queue_run_job(run, ready: true, queue_name: "worker-home-old", created_at: 5.minutes.ago)
    live_worker_queue!("resume-storage-home", hostname: "home-new")
    clear_enqueued_jobs

    result = reconcile_and_execute(run_id: run.id)

    expect(result.repair_executions).to include(
      have_attributes(action: "reenqueue_run", status: "applied", target_id: run.id)
    )
    expect(SolidQueue::Job.where(id: stranded.id)).not_to exist
    expect(workflow.reload.worker_storage_key).to eq("storage-home")
    expect(workflow.workflow_workspace_events.where(event_type: "storage_lost")).not_to exist
    rerouted = enqueued_jobs.select { |queued| queued[:job] == RunJob && queued[:args] == [ run.id ] }
    expect(rerouted.map { |queued| queued[:queue] }).to eq([ "resume-storage-home" ])
  end

  it "skips a multi-queue dead-affinity repair while one planned job is still alive" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: "gone-a")
    dead_job = solid_queue_run_job(run, ready: true, queue_name: "worker-gone-a", created_at: 6.minutes.ago)
    revived_job = solid_queue_run_job(run, ready: true, queue_name: "worker-revived", created_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_on_dead_resume_queue",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ], solid_queue_job_ids: [ dead_job.id, revived_job.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "both queues were dead when planned"
    )
    live_worker_queue!("worker-revived")
    clear_enqueued_jobs

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(SolidQueue::Job.where(id: revived_job.id)).to exist
    expect(enqueued_jobs).to be_empty
  end

  it "skips a planned dead-affinity repair when the queue regains a live consumer" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-recovered")
    queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-recovered", created_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_on_dead_resume_queue",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ], solid_queue_job_ids: [ queue_job.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "queue was stranded when planned"
    )
    live_worker_queue!(queue_job.queue_name)
    clear_enqueued_jobs

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(workflow.reload.worker_storage_key).to eq("storage-recovered")
    expect(SolidQueue::Job.where(id: queue_job.id)).to exist
    expect(enqueued_jobs).to be_empty
  end

  it "skips a planned dead-affinity repair when another repair already created healthy routing" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-raced")
    queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-raced", created_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_on_dead_resume_queue",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ], solid_queue_job_ids: [ queue_job.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "only the dead ready execution existed when planned"
    )
    live_worker_queue!("runs")
    healthy_job = solid_queue_run_job(run, ready: true, queue_name: "runs", created_at: Time.current)
    clear_enqueued_jobs

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(workflow.reload.worker_storage_key).to eq("storage-raced")
    expect(SolidQueue::Job.where(id: [ queue_job.id, healthy_job.id ]).count).to eq(2)
    expect(enqueued_jobs).to be_empty
  end

  it "skips a dead-affinity repair when the ready execution is claimed before conditional removal" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-claimed")
    queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-claimed", created_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_on_dead_resume_queue",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ], solid_queue_job_ids: [ queue_job.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "queue was ready when planned"
    )
    ready = SolidQueue::ReadyExecution.find_by!(job_id: queue_job.id)
    ready.delete
    claiming_process = live_worker_queue!("unrelated", hostname: "claiming-worker")
    SolidQueue::ClaimedExecution.create!(job_id: queue_job.id, process_id: claiming_process.id)
    clear_enqueued_jobs

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(workflow.reload.worker_storage_key).to eq("storage-claimed")
    expect(SolidQueue::Job.where(id: queue_job.id)).to exist
    expect(SolidQueue::ClaimedExecution.where(job_id: queue_job.id)).to exist
    expect(enqueued_jobs).to be_empty
  end

  it "skips a dead-affinity repair when conditional removal fails" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-delete-failed")
    queue_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-delete-failed", created_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_on_dead_resume_queue",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ], solid_queue_job_ids: [ queue_job.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "queue was stranded when planned"
    )
    allow(SolidQueueRunJobPruner).to receive(:delete_ready_job_if!).and_raise(ActiveRecord::StatementInvalid, "delete failed")
    clear_enqueued_jobs

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(workflow.reload.worker_storage_key).to eq("storage-delete-failed")
    expect(SolidQueue::Job.where(id: queue_job.id)).to exist
    expect(enqueued_jobs).to be_empty
  end

  it "does not re-enqueue a queued inline successor while the root RunJob is still claimed" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "succeeded", finished_at: 6.minutes.ago)
    successor = step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    workflow.update_columns(state: "running", started_at: 6.minutes.ago)
    step.update_columns(state: "queued")
    solid_queue_run_job(run, claimed: true, created_at: 5.minutes.ago)

    result = reconcile(workflow_id: workflow.id)
    affected_run_ids = result.issues
      .select { |issue| issue.kind.start_with?("queued_run_") }
      .flat_map { |issue| issue.affected_ids.fetch(:run_ids, []) }

    expect(affected_run_ids).not_to include(successor.id)
  end

  # Production: two Runs sat behind an unfinished SolidQueue job carrying no
  # execution row at all. Nothing claims such a job and nothing marks it
  # failed, so it is unreachable rather than slow -- one had been queued for
  # twelve and a half hours. Every other queued-Run branch looks for a ready
  # row, a failed row, or a claim, so none of them matched it.
  # RunJob is concurrency-limited per Job, so a second Run of the same Job
  # waits as a SolidQueue blocked execution until the semaphore frees. That is
  # a sixth execution state, not "no execution row": treating it as orphaned
  # deleted and re-enqueued a job that was simply waiting its turn.
  it "does not treat a RunJob blocked on its concurrency semaphore as orphaned" do
    run.update_columns(state: "queued", created_at: 3.hours.ago, updated_at: 3.hours.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 3.hours.ago)
    queue_job = solid_queue_run_job(run, created_at: 3.hours.ago)
    SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ClaimedExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ScheduledExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::FailedExecution.where(job_id: queue_job.id).delete_all
    # Execution rows copy their concurrency key from the job, as in production.
    queue_job.update_columns(concurrency_key: "RunJob/job-#{run.job_id}")
    SolidQueue::BlockedExecution.create!(job: queue_job.reload, expires_at: 1.minute.from_now)
    expect(SolidQueue::BlockedExecution.where(job_id: queue_job.id)).to exist

    result = reconcile(run_id: run.id)

    expect(result.issues.map(&:kind)).not_to include("queued_run_with_orphaned_queue_job")
  end

  # Production: the snapshot's separate execution-table reads caught jobs in
  # transit and re-enqueued RunJobs created the same second.
  it "does not call a just-enqueued SolidQueue job orphaned" do
    run.update_columns(state: "queued", created_at: 3.hours.ago, updated_at: 3.hours.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 3.hours.ago, worker_storage_key: "storage-orphan")
    queue_job = solid_queue_run_job(run, queue_name: "resume-storage-orphan", created_at: 10.seconds.ago)
    SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ClaimedExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ScheduledExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::FailedExecution.where(job_id: queue_job.id).delete_all

    result = reconcile(run_id: run.id)

    expect(result.issues.map(&:kind)).not_to include("queued_run_with_orphaned_queue_job")
  end

  # The snapshot reads each execution table in its own query. SolidQueue moves
  # a job between tables atomically, but a move that lands between two reads
  # leaves the job in neither if the destination was read before the source.
  # A job scheduled minutes ago (a delayed retry, a provider backoff) is past
  # the orphan grace when the dispatcher promotes it. Each forward move, made
  # after any one of the reads, must still leave the job seen somewhere.
  {
    "scheduled -> ready" => [ :scheduled, :ready ],
    "blocked -> ready" => [ :blocked, :ready ],
    "ready -> claimed" => [ :ready, :claimed ]
  }.each do |label, (from, to)|
    it "does not call an old job orphaned when it moves #{label} during the snapshot" do
      ensure_solid_queue_test_tables!
      run.update_columns(state: "queued", created_at: 3.hours.ago, updated_at: 3.hours.ago, started_at: nil)
      workflow.update_columns(state: "running", started_at: 3.hours.ago)
      process = SolidQueue::Process.create!(hostname: "worker-1", kind: "Worker", last_heartbeat_at: Time.current,
        pid: 4242, name: "worker-snapshot-race")
      reads = %w[solid_queue_ready_ids solid_queue_claimed solid_queue_failed solid_queue_scheduled solid_queue_blocked]

      (1..4).each do |after_read|
        queue_job = SolidQueue::Job.create!(class_name: "RunJob", queue_name: "runs", priority: 10,
          arguments: { "arguments" => [ run.id ] }, created_at: 3.hours.ago, updated_at: 3.hours.ago,
          scheduled_at: 1.second.ago, concurrency_key: "RunJob/job-#{run.job_id}")
        [ SolidQueue::ReadyExecution, SolidQueue::ClaimedExecution, SolidQueue::ScheduledExecution,
          SolidQueue::FailedExecution, SolidQueue::BlockedExecution ].each { |table| table.where(job_id: queue_job.id).delete_all }
        place = lambda do |state|
          case state
          when :ready then SolidQueue::ReadyExecution.create!(job: queue_job, priority: 10, queue_name: "runs")
          when :claimed then SolidQueue::ClaimedExecution.create!(job: queue_job, process_id: process.id)
          when :scheduled then SolidQueue::ScheduledExecution.create!(job: queue_job, priority: 10, queue_name: "runs",
            scheduled_at: 1.second.ago)
          when :blocked then SolidQueue::BlockedExecution.create!(job: queue_job, expires_at: 1.minute.from_now)
          end
        end
        remove = ->(state) { { ready: SolidQueue::ReadyExecution, claimed: SolidQueue::ClaimedExecution,
          scheduled: SolidQueue::ScheduledExecution, blocked: SolidQueue::BlockedExecution }.fetch(state).where(job_id: queue_job.id).delete_all }
        place.call(from)

        seen = 0
        allow(PerformanceLogging).to receive(:phase).and_wrap_original do |original, name, *args, **kwargs, &block|
          result = original.call(name, *args, **kwargs, &block)
          if reads.any? { |read| name == "work_engine.reconciler.#{read}" }
            seen += 1
            if seen == after_read
              remove.call(from)
              place.call(to)
            end
          end
          result
        end

        result = reconcile(run_id: run.id)

        expect(result.issues.map(&:kind)).not_to include("queued_run_with_orphaned_queue_job"),
          "#{label} after read #{after_read} was called orphaned"
        RSpec::Mocks.space.proxy_for(PerformanceLogging).reset
        queue_job.destroy
      end
    end
  end

  it "classifies a queued Run whose SolidQueue job has no execution row" do
    run.update_columns(state: "queued", created_at: 3.hours.ago, updated_at: 3.hours.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 3.hours.ago, worker_storage_key: "storage-orphan")
    queue_job = solid_queue_run_job(run, queue_name: "resume-storage-orphan", created_at: 3.hours.ago)
    # No execution row of any kind: this is the shape, not an accident.
    SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ClaimedExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::ScheduledExecution.where(job_id: queue_job.id).delete_all
    SolidQueue::FailedExecution.where(job_id: queue_job.id).delete_all

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_with_orphaned_queue_job)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.evidence["solid_queue_state"]).to eq("orphaned_queue_job")
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id
    )
  end

  # Production: a worker whose node went NotReady kept heartbeating to
  # SolidQueue from a container its kubelet had stopped managing. It held four
  # claims for between two and four hours and never advanced any of their Runs
  # past `queued`. Every other staleness check requires the process to have
  # stopped heartbeating first, so nothing looked at it, and because the work
  # was pinned to that worker's storage-affinity resume queue no other worker
  # was eligible -- five idle workers and two starved Jobs.
  it "classifies a queued Run whose claim is hours old even though its worker still heartbeats" do
    ensure_solid_queue_test_tables!
    live_process = SolidQueue::Process.create!(
      hostname: "worker-wedged",
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => %w[runs resume-storage-wedged] },
      name: "worker-wedged:1",
      pid: 456
    )
    run.update_columns(state: "queued", created_at: 5.hours.ago, updated_at: 5.hours.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 5.hours.ago, worker_storage_key: "storage-wedged")
    solid_queue_run_job(
      run,
      claimed: true,
      queue_name: "resume-storage-wedged",
      created_at: 4.hours.ago,
      process_id: live_process.id
    )

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_with_wedged_queue_claim)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.evidence["solid_queue_state"]).to eq("wedged_claim")
    # The whole point: the worker looks healthy and it is still wrong. A check
    # that waited for the heartbeat to stop would wait forever.
    expect(issue.evidence["claim_process_live"]).to eq(true)
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id
    )
  end

  # A distributed grader runs from an immutable snapshot and is never pinned
  # to the Workflow's storage, so its host-admission deferrals are not a
  # pinned Run's. Treating them as one cleared the Workflow's workspace
  # ownership and marked its storage lost; the next pass then reported the
  # (intact) workspace missing and rebuilt it.
  it "does not treat a distributed grader's deferrals as a pinned Run's exhausted budget" do
    ensure_solid_queue_test_tables!
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 100, state: "succeeded")
    grader = workflow.steps.create!(
      kind: "grader", position: 101, state: "queued",
      placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
      depends_on_ids: [ fanout.id ],
      details: { "name" => "rspec", "command" => "bin/rspec", "required" => true }
    )
    grader_run = grader.runs.create!(job:, trigger_kind: workflow.trigger_kind, agent_provider: job.agent_provider,
                                     state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago)
    update_columns_with_artifacts(workflow, state: "running",
      started_at: 20.minutes.ago,
      worker_hostname: "worker-critical",
      worker_storage_key: "storage-critical",
      artifacts: {
        "run_host_admission" => {
          "reason" => "host_resource_semaphore_busy",
          "run_id" => grader_run.id,
          "deferral_count" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "deferral_budget" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "hostname" => "worker-critical"
        }
      }
    )
    solid_queue_run_job(grader_run, run_at: 15.seconds.from_now, queue_name: "runs", created_at: Time.current)

    result = reconcile(run_id: grader_run.id)

    expect(kind(result, :queued_run_host_admission_deferral_budget_exhausted)).to be_nil
  end

  it "classifies a pinned queued Run that exhausted its host admission deferral budget" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, started_at: nil)
    update_columns_with_artifacts(workflow, state: "running",
      started_at: 20.minutes.ago,
      worker_hostname: "worker-critical",
      worker_storage_key: "storage-critical",
      artifacts: {
        "run_host_admission" => {
          "reason" => "host_resource_semaphore_busy",
          "run_id" => run.id,
          "deferral_count" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "deferral_budget" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "hostname" => "worker-critical"
        }
      }
    )
    queue_job = solid_queue_run_job(run, run_at: 15.seconds.from_now, queue_name: "resume-storage-critical", created_at: Time.current)

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_host_admission_deferral_budget_exhausted)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.affected_ids[:solid_queue_job_ids]).to eq([ queue_job.id ])
    expect(issue.evidence["solid_queue_state"]).to eq("host_admission_deferral_budget_exhausted")
    expect(issue.evidence.dig("run_host_admission", "deferral_count")).to eq(RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET)
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id
    )
  end

  it "classifies a queued Run stuck in a healthy re-enqueue loop and clears placement affinity before retrying" do
    ensure_solid_queue_test_tables!
    frozen_at = 3.hours.ago
    run.update_columns(state: "queued", created_at: frozen_at, updated_at: frozen_at, started_at: nil)
    workflow.update_columns(
      state: "running",
      started_at: frozen_at,
      updated_at: 30.seconds.ago,
      worker_hostname: "worker-loop",
      worker_storage_key: "storage-loop"
    )
    queue_job = solid_queue_run_job(run, run_at: 15.seconds.from_now, queue_name: "runs", created_at: 30.seconds.ago)

    result = reconcile_and_execute(run_id: run.id)
    issue = kind(result, :queued_run_in_healthy_reenqueue_loop)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "reenqueue_run"
    )
    expect(issue.affected_ids[:solid_queue_job_ids]).to eq([ queue_job.id ])
    expect(issue.evidence["solid_queue_state"]).to eq("healthy_reenqueue_loop")
    expect(plan(result, :reenqueue_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      execution_steps: [ "Workflow#clear_worker_affinity", "Run#reenqueue!" ]
    )
    expect(workflow.reload.worker_storage_key).to be_nil
    expect(workflow.worker_hostname).to be_nil
  end

  it "leaves a recently queued Run waiting for capacity out of the healthy re-enqueue loop detector" do
    ensure_solid_queue_test_tables!
    frozen_at = 10.minutes.ago
    run.update_columns(state: "queued", created_at: frozen_at, updated_at: frozen_at, started_at: nil)
    workflow.update_columns(
      state: "running",
      started_at: frozen_at,
      updated_at: 30.seconds.ago,
      worker_hostname: "worker-busy",
      worker_storage_key: "storage-busy"
    )
    solid_queue_run_job(run, run_at: 15.seconds.from_now, queue_name: "runs", created_at: 30.seconds.ago)

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_in_healthy_reenqueue_loop)).to be_nil
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  it "ignores exhausted host admission deferral evidence from a different Run" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, started_at: nil)
    update_columns_with_artifacts(workflow, state: "running",
      started_at: 20.minutes.ago,
      worker_hostname: "worker-critical",
      worker_storage_key: "storage-critical",
      artifacts: {
        "run_host_admission" => {
          "reason" => "local_worker_pressure_critical",
          "run_id" => run.id + 10_000,
          "deferral_count" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "deferral_budget" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "hostname" => "worker-critical"
        }
      }
    )
    solid_queue_run_job(run, run_at: 15.seconds.from_now, queue_name: "runs", created_at: Time.current)

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_host_admission_deferral_budget_exhausted)).to be_nil
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  # The threshold is generous on purpose: a real agent run takes many minutes
  # and sometimes hours, so a claim that is merely recent is work in progress.
  it "leaves a recent claim alone while its worker heartbeats" do
    ensure_solid_queue_test_tables!
    live_process = SolidQueue::Process.create!(
      hostname: "worker-busy",
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: { "queues" => %w[runs resume-storage-busy] },
      name: "worker-busy:1",
      pid: 457
    )
    run.update_columns(state: "queued", created_at: 40.minutes.ago, updated_at: 40.minutes.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 40.minutes.ago, worker_storage_key: "storage-busy")
    solid_queue_run_job(
      run,
      claimed: true,
      queue_name: "resume-storage-busy",
      created_at: 20.minutes.ago,
      process_id: live_process.id
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_with_wedged_queue_claim)).to be_nil
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  # Regression: a worker on an old release crashed one grader Run's RunJob
  # once a minute, the reconciler re-enqueued it every time, and a ten-Job
  # landing bundle waited on that Run for over an hour.
  describe "a Run whose RunJob keeps crashing before it starts" do
    before do
      run.update_columns(state: "queued", created_at: 30.minutes.ago, updated_at: 30.minutes.ago, started_at: nil)
      workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    end

    def crash!(at)
      solid_queue_run_job(run, failed: true, created_at: at,
                               error: { exception_class: "NoMethodError", message: "undefined method 'id' for nil" }.to_json)
    end

    it "still re-enqueues after a single failed execution" do
      crash!(5.minutes.ago)

      result = reconcile(run_id: run.id)

      expect(kind(result, :queued_run_solid_queue_failed_execution)).to be_present
      expect(kind(result, :queued_run_repeated_queue_execution_failure)).to be_nil
    end

    it "fails the Run with the crash once it has failed repeatedly" do
      crash!(20.minutes.ago)
      crash!(10.minutes.ago)
      crash!(2.minutes.ago)

      result = reconcile_and_execute(run_id: run.id)

      expect(kind(result, :queued_run_repeated_queue_execution_failure)).to be_present
      expect(result.repair_plans.map(&:action)).to include("fail_run_after_repeated_queue_failure")
      expect(run.reload).to be_failed
      expect(run.run_diagnostic).to have_attributes(
        problem_code: "run_job_crashed",
        error_class: "NoMethodError",
        error_message: include("undefined method 'id' for nil")
      )
      expect(RunFailureClassification.find_by(run_id: run.id)).to have_attributes(classification: "run_job_crashed", retryable: true)
    end
  end

  # An earlier Run's RunJob can drive later Runs of the Workflow inline, so a
  # workflow-mate's queue jobs count as this Run's. A failed SolidQueue job is
  # never finished, though: production blamed a later Run on a mate's job
  # that had failed before that Run even existed, re-enqueued it every pass
  # (nineteen times in twenty minutes), and never reached the repeated-failure
  # limit, which counts only the Run's own jobs. A mate's failure explains a
  # queued Run only if the Run existed when the job failed.
  # When no live worker can run a Run, Run#enqueue_run_job creates no RunJob:
  # it records a no_capable_worker start block and schedules a
  # WorkflowPhaseAdmissionJob instead. The queued-Run classifier only reads
  # RunJobs, so such a Run looked jobless, was re-enqueued, blocked again, and
  # was flagged again on the next pass, for as long as the worker was missing.
  it "does not re-enqueue a queued Run whose Workflow is waiting for a capable worker" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    StepDispatcher.record_start_blocked!(
      workflow, RunQueueResolver::BLOCKED_OUTCOME,
      backoff: 5.minutes, details: { "step_id" => step.id, "step_kind" => step.kind }
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  it "still re-enqueues a jobless queued Run once its capability block's check is overdue" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, started_at: nil)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    StepDispatcher.record_start_blocked!(
      workflow, RunQueueResolver::BLOCKED_OUTCOME,
      backoff: 5.minutes, details: { "step_id" => step.id, "step_kind" => step.kind }
    )

    result = travel(10.minutes) { reconcile(run_id: run.id) }

    expect(kind(result, :queued_run_without_queue_claim)).to be_present
  end

  describe "a workflow-mate's failed RunJob" do
    let(:later_step) { workflow.steps.create!(kind: "pr_open", position: step.position + 10, state: "queued") }

    before do
      workflow.update_columns(state: "running", started_at: 2.hours.ago)
      run.update_columns(state: "failed", created_at: 90.minutes.ago, started_at: 90.minutes.ago, finished_at: 80.minutes.ago)
    end

    def later_run(created_at:)
      Run.create!(job:, step: later_step, trigger_kind: "initial", agent_provider: job.agent_provider,
                  state: "queued", created_at:, updated_at: created_at)
    end

    it "is not blamed for a Run created after it failed" do
      solid_queue_run_job(run, failed: true, created_at: 85.minutes.ago)
      queued = later_run(created_at: 30.minutes.ago)

      result = reconcile(run_id: queued.id)

      expect(kind(result, :queued_run_solid_queue_failed_execution)).to be_nil
    end

    it "is still blamed for a Run that existed when it failed" do
      queued = later_run(created_at: 30.minutes.ago)
      solid_queue_run_job(run, failed: true, created_at: 20.minutes.ago)

      result = reconcile(run_id: queued.id)

      expect(kind(result, :queued_run_solid_queue_failed_execution)).to be_present
    end
  end

  it "does not repair a queued Run when a healthy queue job exists beside stale failed queue jobs" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-dead")
    solid_queue_run_job(run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)
    solid_queue_run_job(run, ready: true, queue_name: "runs", created_at: 4.minutes.ago)

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_on_dead_resume_queue)).to be_nil
    expect(kind(result, :queued_run_solid_queue_failed_execution)).to be_nil
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  it "skips an obsolete queued Run on a terminal Step instead of re-enqueueing it" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "succeeded", started_at: 6.minutes.ago, finished_at: 5.minutes.ago)
    stale = step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    workflow.update_columns(state: "running", started_at: 6.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 6.minutes.ago, finished_at: 5.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    issue = kind(result, :active_run_on_terminal_step)
    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "skip_obsolete_run"
    )
    expect(issue.affected_ids[:run_ids]).to eq([ stale.id ])
    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(plan(result, :skip_obsolete_run)).to have_attributes(
      auto_executable: true,
      target_type: "Run",
      target_id: stale.id
    )
    expect(plan(result, :reenqueue_run)).to be_nil
    expect(stale.reload).to be_skipped
    expect(step.reload).to be_succeeded
  end

  # Parallel grader Runs each get their own RunJob; none executes a sibling.
  # Counting a sibling's live claim as this Run's queue job hid a grader that
  # had lost its RunJob for as long as any other grader in the fan-out ran.
  it "flags a parallel grader Run with no queue job even while a sibling grader holds a live claim" do
    ensure_solid_queue_test_tables!
    allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    live_process = SolidQueue::Process.create!(
      hostname: "compute-a", kind: "worker", last_heartbeat_at: Time.current,
      metadata: { "queues" => %w[runs] }, name: "compute-a:1", pid: 456
    )
    grader_run = lambda do |position, name|
      grader_step = workflow.steps.create!(
        kind: "grader", position: step.position + position, state: "queued",
        placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT, details: { "name" => name }
      )
      grader_step.runs.create!(
        job: job, user: job.user, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
        state: "queued", created_at: 30.minutes.ago, updated_at: 30.minutes.ago
      )
    end
    running = grader_run.call(1, "rspec-ci")
    running.update_columns(state: "running", started_at: 25.minutes.ago, last_heartbeat_at: Time.current)
    solid_queue_run_job(running, claimed: true, process_id: live_process.id, created_at: 25.minutes.ago)
    stranded = grader_run.call(2, "plugins-kotlin-rspec-ci")

    result = reconcile(run_id: stranded.id)

    expect(kind(result, :queued_run_without_queue_claim)).to be_present
    expect(plan(result, :reenqueue_run)).to have_attributes(target_id: stranded.id)
  end

  it "does not plan reenqueue_run for a queued Run while an auto-retry attempt is already pending for the workflow" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      agent_provider: "claude",
      failure_classification: "timeout",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 1.minute.from_now
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(plan(result, :reenqueue_run)).to be_nil
  end

  it "re-enqueues a queued Run when only an older workflow Run has a pending auto-retry" do
    ensure_solid_queue_test_tables!
    older_run = run
    older_run.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 9.minutes.ago)
    queued_step = workflow.steps.create!(kind: "pr_open", position: step.position + 1, state: "queued")
    queued_run = queued_step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: older_run,
      agent_provider: "claude",
      failure_classification: "timeout",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 1.minute.from_now
    )

    result = reconcile(run_id: queued_run.id)

    expect(kind(result, :queued_run_without_queue_claim)).to be_present
    expect(plan(result, :reenqueue_run)).to have_attributes(auto_executable: true, target_id: queued_run.id)
  end

  # Regression: a landing bundle sat two hours behind one never-started
  # macOS grader after three of its required rspec shards had failed.
  describe "a never-started grader behind a grader_collect that already has a failed required grader" do
    let(:failed_grader) { workflow.steps.create!(kind: "grader", position: 40, state: "failed", details: { "name" => "rspec", "required" => true }) }
    let(:starved_grader) { workflow.steps.create!(kind: "grader", position: 41, state: "queued", details: { "name" => "ios", "required" => true }) }
    let!(:collect_step) do
      workflow.steps.create!(kind: "grader_collect", position: 42, state: "queued", depends_on_ids: [ failed_grader.id, starved_grader.id ])
    end
    let!(:starved_run) do
      starved_grader.runs.create!(job: job, user: job.user, trigger_kind: workflow.trigger_kind,
                                  agent_provider: workflow.agent_provider, state: "queued",
                                  created_at: 2.hours.ago, updated_at: 2.hours.ago)
    end

    before do
      ensure_solid_queue_test_tables!
      workflow.update_columns(state: "running", started_at: 3.hours.ago)
      solid_queue_run_job(starved_run, ready: true, created_at: 2.hours.ago)
    end

    it "cancels the starved grader so grader_collect can settle" do
      workflow.steps.where("position < ?", failed_grader.position).update_all(state: "succeeded", finished_at: 1.hour.ago)
      failed_grader.update!(next_step: starved_grader)
      starved_grader.update!(next_step: collect_step)

      result = reconcile_and_execute(workflow_id: workflow.id)

      expect(kind(result, :queued_grader_starving_failed_collect)).to be_present
      expect(starved_run.reload).to be_cancelled
      expect(starved_grader.reload).to be_cancelled
      expect(collect_step.reload.runs).to exist
    end

    # Regression: the cancel cascaded `upstream_step_cancelled` to
    # grader_collect and everything after it, so a failing landing bundle
    # ended *cancelled* -- which the merge-train failure handler treats as an
    # operator abort: no multisect, no landing fix, every member's approval
    # cleared. The starved grader must settle collect, not end the Workflow.
    it "lets grader_collect judge the failure instead of cancelling the Workflow" do
      land_step = workflow.steps.create!(kind: "merge_train_land", position: 43, state: "queued", depends_on_ids: [ collect_step.id ])

      reconcile_and_execute(workflow_id: workflow.id)

      expect(starved_grader.reload).to be_cancelled
      expect(collect_step.reload).to be_queued
      expect(land_step.reload).to be_queued
      expect(workflow.reload).to be_running
    end

    # A worker can claim the grader between the repair's checks and its
    # cancel. The checks must be repeated under the lineage lock, or the
    # claimed grader's process keeps running under a cancelled Run.
    it "leaves a grader a worker claimed after the checks running" do
      allow(Step).to receive(:suppress_cancel_cascade).and_wrap_original do |original, &block|
        starved_run.update_columns(state: "running", started_at: Time.current)
        starved_grader.update_columns(state: "running")
        original.call(&block)
      end

      reconcile_and_execute(workflow_id: workflow.id)

      expect(starved_run.reload).to be_running
      expect(starved_grader.reload).to be_running
      expect(collect_step.reload.runs).to be_empty
    end

    # Under MySQL's REPEATABLE READ the recheck's plain reload answered from
    # the snapshot Lineage.lock! took before waiting on the claim's locks, so
    # it still saw the Run queued; the recheck reads with locking reads.
    it "sees the claim even when plain re-reads answer from a snapshot" do
      stage_repeatable_read_snapshot!(Run, Step, Workflow)
      allow(Step).to receive(:suppress_cancel_cascade).and_wrap_original do |original, &block|
        Run.where(id: starved_run.id).update_all(state: "running", started_at: Time.current)
        Step.where(id: starved_grader.id).update_all(state: "running")
        original.call(&block)
      end

      reconcile_and_execute(workflow_id: workflow.id)

      expect(Run.find(starved_run.id)).to be_running
      expect(Step.find(starved_grader.id)).to be_running
      expect(collect_step.reload.runs).to be_empty
    end

    it "hands the settled grader_collect to the dispatcher" do
      # A running train has finished everything before its graders.
      workflow.steps.where("position < ?", failed_grader.position).update_all(state: "succeeded", finished_at: 1.hour.ago)

      failed_grader.update_columns(next_step_id: starved_grader.id)
      starved_grader.update_columns(next_step_id: collect_step.id)

      reconcile_and_execute(workflow_id: workflow.id)

      expect(collect_step.reload.runs).to exist
      expect(workflow.reload).to be_running
    end

    it "leaves the grader alone while it is recent" do
      starved_run.update_columns(created_at: 5.minutes.ago)

      expect(kind(reconcile(workflow_id: workflow.id), :queued_grader_starving_failed_collect)).to be_nil
    end

    it "leaves the grader alone while no required sibling has failed" do
      failed_grader.update_columns(state: "succeeded")

      expect(kind(reconcile(workflow_id: workflow.id), :queued_grader_starving_failed_collect)).to be_nil
    end

    it "waits while another sibling grader is still running" do
      workflow.steps.create!(kind: "grader", position: 43, state: "running", details: { "name" => "lint", "required" => true })
        .tap { |running| collect_step.update!(depends_on_ids: collect_step.depends_on_ids + [ running.id ]) }

      expect(kind(reconcile(workflow_id: workflow.id), :queued_grader_starving_failed_collect)).to be_nil
    end
  end

  it "marks a queued grader_collect Run failed instead of reenqueueing once its required grader conclusion is already cached failed for the same commit" do
    ensure_solid_queue_test_tables!
    loop_id = SecureRandom.uuid
    collect_step = workflow.steps.create!(kind: "grader_collect", position: 50, iteration: 2, loop_id: loop_id)
    collect_run = collect_step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    workflow.update_columns(state: "running", started_at: 10.minutes.ago, worker_storage_key: "storage-dead")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "cafefeed")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "fp-1")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      commit_sha: "cafefeed",
      grader_fingerprint: "fp-1",
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "failed",
      checked_at: 6.minutes.ago
    )
    solid_queue_run_job(collect_run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)

    result = reconcile_and_execute(run_id: collect_run.id)
    issue = kind(result, :queued_grader_collect_cached_failure)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "mark_cached_grader_collect_failed"
    )
    expect(kind(result, :queued_run_on_dead_resume_queue)).to be_nil
    expect(plan(result, :reenqueue_run)).to be_nil
    expect(plan(result, :mark_cached_grader_collect_failed)).to have_attributes(auto_executable: true)
    expect(collect_run.reload).to have_attributes(state: "failed", agent_outcome: "grader_failure")
    expect(collect_step.reload).to be_failed
    expect(collect_run.run_failure_classification).to have_attributes(classification: "grader_failure")
  end

  it "still allows one reenqueue for a grader_collect Run that never had a queue claim, even with a cached failed conclusion for the same commit" do
    ensure_solid_queue_test_tables!
    loop_id = SecureRandom.uuid
    collect_step = workflow.steps.create!(kind: "grader_collect", position: 50, iteration: 2, loop_id: loop_id)
    collect_run = collect_step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago
    )
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY, "cafefeed")
    workflow.set_artifact!(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY, "fp-1")
    GraderConclusion.create!(
      repository: job.repository,
      job: job,
      workflow: workflow,
      commit_sha: "cafefeed",
      grader_fingerprint: "fp-1",
      grader_name: GraderConclusion::AGGREGATE_NAME,
      required: true,
      status: "failed",
      checked_at: 6.minutes.ago
    )

    result = reconcile(run_id: collect_run.id)
    issue = kind(result, :queued_run_without_queue_claim)

    expect(issue).to have_attributes(safe_to_auto_repair: true, recommended_repair_action: "reenqueue_run")
    expect(kind(result, :queued_grader_collect_cached_failure)).to be_nil
    expect(plan(result, :reenqueue_run)).to have_attributes(auto_executable: true, target_id: collect_run.id)
  end

  it "declines to reenqueue a Run through the executor precondition re-check when a retry attempt becomes pending after planning" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      agent_provider: "claude",
      failure_classification: "timeout",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 1.minute.from_now
    )
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_without_queue_claim",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "stale plan computed before the retry attempt existed"
    )

    execution = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(run.reload.state).to eq("queued")
  end

  it "declines to defer a landing Job through the executor precondition re-check when active landing work exists" do
    workflow.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    job.update!(state: "landing", approved_at: 2.minutes.ago, approved_via: "operator")
    intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "auto_merge",
      state: "blocked",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow,
      blocked_reason: "admission_control"
    )
    unit.work_unit_members.create!(job: job, role: "primary")
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "landing_job_without_active_runtime_work",
      action: "defer_orphaned_landing_job",
      auto_executable: true,
      target_type: "Job",
      target_id: job.id,
      affected_ids: { job_ids: [ job.id ] },
      execution_steps: [ "Job#defer_landing!" ],
      preconditions: {},
      reason: "stale plan computed before the landing WorkUnit was visible"
    )

    execution = WorkEngine::RepairExecutor::Policies::DeferOrphanedLandingJob.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(job.reload).to be_landing
  end

  it "declines to fail an implemented missing-PR Job when active WorkUnit ownership appears after planning" do
    implemented_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "implemented",
      pr_number: nil,
      external_pr_number: nil,
      fork_review_pr_number: nil
    )
    active_work_unit_for(implemented_job)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "implemented_job_missing_pr",
      action: "fail_implemented_job_missing_pr",
      auto_executable: true,
      target_type: "Job",
      target_id: implemented_job.id,
      affected_ids: { job_ids: [ implemented_job.id ] },
      execution_steps: [ "Job#force_fail!" ],
      preconditions: {},
      reason: "stale plan computed before the WorkUnit was visible"
    )

    execution = WorkEngine::RepairExecutor::Policies::FailImplementedJobMissingPr.new(plan: stale_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: stale_plan.target_id)
    expect(implemented_job.reload).to be_implemented
  end

  it "cancels active workflows on closed jobs in the global reconciliation scope" do
    ensure_solid_queue_test_tables!
    workflow.update_columns(state: "running", started_at: 45.minutes.ago)
    step.update_columns(state: "running", started_at: 45.minutes.ago)
    run.update_columns(state: "running", started_at: 45.minutes.ago, last_heartbeat_at: 40.minutes.ago)
    job.update_columns(state: "closed", finished_at: 30.minutes.ago, closure_reason: "operator_cancelled")
    solid_queue_run_job(run, claimed: true, created_at: 45.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :closed_job_active_runtime_work)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_workflow_for_closed_job"
    )
    expect(kind(result, :running_run_without_live_worker_evidence)).to be_nil
    expect(plan(result, :cancel_workflow_for_closed_job)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_workflow_for_closed_job, workflow))
    expect(workflow.reload).to be_cancelled
    expect(step.reload).to be_cancelled
    expect(run.reload).to be_cancelled
  end

  it "cancels queued workflows on closed jobs after their WorkUnit was already cancelled" do
    workflow.update_columns(state: "queued", started_at: nil)
    step.update_columns(state: "queued", started_at: nil)
    run.update_columns(state: "queued", started_at: nil)
    unit = workflow.work_unit
    unit.mark_terminal!("cancelled")
    job.update_columns(state: "closed", finished_at: 30.minutes.ago, closure_reason: "operator_cancelled")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :closed_job_active_runtime_work)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_workflow_for_closed_job"
    )
    expect(kind(result, :closed_job_active_runtime_work).affected_ids.fetch(:work_unit_ids)).to include(unit.id)
    expect(kind(result, :closed_job_active_runtime_work).evidence).to include(
      "terminal_work_unit_id" => unit.id,
      "terminal_work_unit_state" => "cancelled"
    )
    expect(plan(result, :cancel_workflow_for_closed_job)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_workflow_for_closed_job, workflow))
    expect(workflow.reload).to be_cancelled
    expect(step.reload).to be_cancelled
    expect(run.reload).to be_cancelled
  end

  it "does not cancel a workflow handed from a terminal WorkUnit to an active replacement" do
    workflow.update_columns(state: "running", started_at: 45.minutes.ago)
    step.update_columns(state: "running", started_at: 45.minutes.ago)
    run.update_columns(state: "running", started_at: 45.minutes.ago, last_heartbeat_at: 40.minutes.ago)
    stale_unit = workflow.work_unit
    stale_unit.mark_terminal!("cancelled")
    stale_unit.work_intent.cancel!
    replacement_intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    replacement = WorkUnit.new(
      work_intent: replacement_intent,
      kind: "initial",
      state: "running",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    replacement.save!(validate: false)
    job.update_columns(state: "closed", finished_at: 30.minutes.ago, closure_reason: "operator_cancelled")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :closed_job_active_runtime_work)).to be_nil
    expect(plan(result, :cancel_workflow_for_closed_job)).to be_nil
    expect(result.repair_executions).to be_empty
    expect(workflow.reload).to be_running
    expect(replacement.reload).to be_running
  end

  it "cancels child workflows on closed jobs" do
    ensure_solid_queue_test_tables!
    visual_diff = Workflow.create!(
      job: job,
      user: job.user,
      trigger_kind: "visual_diff",
      agent_provider: job.agent_provider,
      state: "running",
      started_at: 45.minutes.ago
    )
    visual_step = Step.create!(workflow: visual_diff, kind: "implement", position: 0, state: "running", started_at: 45.minutes.ago)
    visual_run = Run.create!(
      job: job,
      step: visual_step,
      trigger_kind: "visual_diff",
      agent_provider: job.agent_provider,
      state: "running",
      started_at: 45.minutes.ago,
      last_heartbeat_at: 40.minutes.ago
    )
    attach_work_unit(visual_diff, kind: "visual_diff", state: "running")
    job.update_columns(state: "closed", finished_at: 30.minutes.ago, closure_reason: "operator_cancelled")
    solid_queue_run_job(visual_run, claimed: true, created_at: 45.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :closed_job_active_runtime_work)).to have_attributes(
      recommended_repair_action: "cancel_workflow_for_closed_job"
    )
    expect(result.repair_plans.map { |repair_plan| [ repair_plan.action, repair_plan.target_type, repair_plan.target_id ] }).to include(
      [ "cancel_workflow_for_closed_job", "Workflow", visual_diff.id ]
    )
    expect(visual_diff.reload).to be_cancelled
    expect(visual_step.reload).to be_cancelled
    expect(visual_run.reload).to be_cancelled
  end

  it "ignores ordinary legacy active workflows on closed jobs" do
    closed = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 197,
      state: "running"
    )
    legacy = Workflow.create!(
      job: closed,
      user: closed.user,
      trigger_kind: "ci_failure",
      agent_provider: closed.agent_provider,
      state: "running",
      started_at: 15.minutes.ago
    )
    Step.create!(workflow: legacy, kind: "grader_collect", position: 0, state: "running")
    closed.update_columns(state: "closed", finished_at: 20.minutes.ago, closure_reason: "pr_merged")

    result = reconcile(job_id: closed.id)

    expect(kind(result, :closed_job_active_runtime_work)).to be_nil
  end

  it "includes active job workflows after their WorkUnit has already failed" do
    ensure_solid_queue_test_tables!
    job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago)
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 30.seconds.ago)
    attach_work_unit(workflow, state: "failed")
    spawned_process = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "retired-worker",
      pid: 12345,
      pgid: 12345,
      started_at: 9.minutes.ago,
      last_chunk_at: 8.minutes.ago,
      finished_at: 7.minutes.ago,
      outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(job_id: job.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died"
    )
    expect(issue.affected_ids.fetch(:spawned_process_ids)).to include(spawned_process.id)
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to have_attributes(
      auto_executable: true,
      target_id: run.id
    )
  end

  it "does not fail a run as worker-died over an orphaned helper process while its worker still holds the claim" do
    job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 12.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago)
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 158.seconds.ago)
    solid_queue_run_job(run, claimed: true, created_at: 1.minute.ago)
    SpawnedProcess.create!(
      run: run, workflow: workflow, kind: "grader", command: "bundle exec rspec", hostname: "worker-1",
      pid: 4242, pgid: 4242, started_at: 9.minutes.ago, last_chunk_at: 8.minutes.ago,
      finished_at: 7.minutes.ago, outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(job_id: job.id)

    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to be_nil
    issue = kind(result, :running_run_without_live_worker_evidence)
    expect(issue&.recommended_repair_action).not_to eq("fail_run_as_worker_died")
  end

  # Regression (formal/SyrusModel/WorkerEvidence.lean): an inline-chained Run
  # executes inside an earlier Run's RunJob, so its worker's claim is a
  # workflow-mate's. The orphan guard above read only the Run's own claim, so
  # the same orphaned helper still failed a healthy chained Run.
  it "does not fail an inline-chained run as worker-died while the chain's worker still holds the claim" do
    job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 12.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 11.minutes.ago, finished_at: 10.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 11.minutes.ago, finished_at: 10.minutes.ago)
    chained_step = workflow.steps.where.not(id: step.id).order(:position, :id).first
    chained_step.update_columns(state: "running", started_at: 10.minutes.ago)
    chained = chained_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude",
                                        state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 158.seconds.ago)
    solid_queue_run_job(run, claimed: true, created_at: 1.minute.ago)
    SpawnedProcess.create!(
      run: chained, workflow: workflow, kind: "grader", command: "bundle exec rspec", hostname: "worker-1",
      pid: 4243, pgid: 4243, started_at: 9.minutes.ago, last_chunk_at: 8.minutes.ago,
      finished_at: 7.minutes.ago, outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(job_id: job.id)

    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to be_nil
    issue = kind(result, :running_run_without_live_worker_evidence)
    expect(issue&.recommended_repair_action).not_to eq("fail_run_as_worker_died")
  end

  it "does not treat an inline-chained run as detached while the chain's worker still holds the claim" do
    job.update_columns(state: "running")
    workflow.update_columns(state: "running", started_at: 12.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 11.minutes.ago, finished_at: 10.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 11.minutes.ago, finished_at: 10.minutes.ago)
    chained_step = workflow.steps.where.not(id: step.id).order(:position, :id).first
    chained_step.update_columns(state: "running", started_at: 10.minutes.ago)
    chained_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude",
                              state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 4.minutes.ago)
    solid_queue_run_job(run, claimed: true, created_at: 1.minute.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(job_id: job.id)

    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to be_nil
    issue = kind(result, :running_run_without_live_worker_evidence)
    expect(issue&.recommended_repair_action).not_to eq("fail_run_as_worker_died")
  end

  it "ignores replay workflows without WorkUnits on closed jobs" do
    closed = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 198,
      state: "running"
    )
    replay = Workflow.create!(
      job: closed,
      user: closed.user,
      trigger_kind: "replay",
      agent_provider: closed.agent_provider,
      state: "running",
      started_at: 15.minutes.ago
    )
    replay_step = Step.create!(workflow: replay, kind: "grader_collect", position: 0, state: "running")
    replay_run = Run.create!(job: closed, step: replay_step, trigger_kind: replay.trigger_kind, agent_provider: "claude", state: "running")
    closed.update_columns(
      state: "closed", finished_at: 20.minutes.ago, closure_reason: "pr_merged",
      source_issue_closed_at: 20.minutes.ago
    )

    result = reconcile_and_execute(job_id: closed.id)

    expect(kind(result, :closed_job_active_runtime_work)).to be_nil
    expect(result.repair_executions).to be_empty
    expect(replay.reload).to be_running
    expect(replay_step.reload).to be_running
    expect(replay_run.reload).to be_running
  end

  it "cancels requested WorkIntents left behind by closed jobs" do
    closed = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 199,
      state: "closed",
      finished_at: 10.minutes.ago,
      closure_reason: "pr_merged"
    )
    intent = WorkIntent.create!(
      kind: "ci_failure",
      state: "requested",
      repository: closed.repository,
      scope_type: "job",
      scope_id: closed.id,
      actor: closed.user,
      source_type: "spec"
    )
    terminal_unit = WorkUnit.create!(
      work_intent: intent,
      kind: "ci_failure",
      state: "failed",
      repository: closed.repository,
      scope_type: "job",
      scope_id: closed.id,
      finished_at: 5.minutes.ago
    )
    terminal_unit.work_unit_members.create!(job: closed, role: "primary")

    result = reconcile_and_execute(job_id: closed.id)

    expect(kind(result, :closed_job_requested_work_intent)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_work_intent_for_closed_job"
    )
    expect(kind(result, :succeeded_work_unit_unsatisfied_intent)).to be_nil
    expect(plan(result, :cancel_work_intent_for_closed_job)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_work_intent_for_closed_job, intent))
    expect(intent.reload).to be_cancelled
  end

  it "does not cancel requested WorkIntents for closed jobs while a WorkUnit is still active" do
    closed = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 200,
      state: "running"
    )
    intent = WorkIntent.create!(
      kind: "ci_failure",
      state: "requested",
      repository: closed.repository,
      scope_type: "job",
      scope_id: closed.id,
      actor: closed.user,
      source_type: "spec"
    )
    workflow = Workflow.create!(job: closed, user: closed.user, trigger_kind: "ci_failure", agent_provider: "claude", state: "running")
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "ci_failure",
      state: "running",
      repository: closed.repository,
      scope_type: "job",
      scope_id: closed.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: closed, role: "primary")
    closed.update_columns(state: "closed", finished_at: 10.minutes.ago, closure_reason: "pr_merged")

    result = reconcile(job_id: closed.id)

    expect(kind(result, :closed_job_requested_work_intent)).to be_nil
    expect(plan(result, :cancel_work_intent_for_closed_job)).to be_nil
    expect(intent.reload).to be_requested
  end

  it "cancels shared requested WorkIntents when all member jobs are closed" do
    first = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 201,
      state: "closed",
      finished_at: 10.minutes.ago,
      closure_reason: "pr_merged"
    )
    second = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 202,
      state: "closed",
      finished_at: 9.minutes.ago,
      closure_reason: "pr_merged"
    )
    intent = WorkIntent.create!(
      kind: "job_bundle",
      state: "requested",
      repository: first.repository,
      scope_type: "repository",
      scope_id: first.repository_id,
      actor: first.user,
      source_type: "spec"
    )
    terminal_unit = WorkUnit.create!(
      work_intent: intent,
      kind: "job_bundle",
      state: "failed",
      repository: first.repository,
      scope_type: "repository",
      scope_id: first.repository_id,
      finished_at: 5.minutes.ago
    )
    terminal_unit.work_unit_members.create!(job: first, role: "primary")
    terminal_unit.work_unit_members.create!(job: second, role: "member")

    result = reconcile_and_execute(job_id: first.id)

    expect(kind(result, :closed_job_requested_work_intent)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_work_intent_for_closed_job"
    )
    expect(plan(result, :cancel_work_intent_for_closed_job)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_work_intent_for_closed_job, intent))
    expect(intent.reload).to be_cancelled
  end

  it "does not cancel shared requested WorkIntents while a member job is still open" do
    closed = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 203,
      state: "closed",
      finished_at: 10.minutes.ago,
      closure_reason: "pr_merged"
    )
    open = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 204,
      state: "approved"
    )
    intent = WorkIntent.create!(
      kind: "job_bundle",
      state: "requested",
      repository: closed.repository,
      scope_type: "repository",
      scope_id: closed.repository_id,
      actor: closed.user,
      source_type: "spec"
    )
    terminal_unit = WorkUnit.create!(
      work_intent: intent,
      kind: "job_bundle",
      state: "failed",
      repository: closed.repository,
      scope_type: "repository",
      scope_id: closed.repository_id,
      finished_at: 5.minutes.ago
    )
    terminal_unit.work_unit_members.create!(job: closed, role: "primary")
    terminal_unit.work_unit_members.create!(job: open, role: "member")

    result = reconcile(job_id: closed.id)

    expect(kind(result, :closed_job_requested_work_intent)).to be_nil
    expect(plan(result, :cancel_work_intent_for_closed_job)).to be_nil
    expect(intent.reload).to be_requested
  end

  it "classifies running jobs without WorkUnit-owned runtime even when a legacy Workflow row is active" do
    running = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 205,
      state: "running",
      updated_at: 20.minutes.ago
    )
    legacy = Workflow.create!(
      job: running,
      user: running.user,
      trigger_kind: "ci_failure",
      agent_provider: running.agent_provider,
      state: "running",
      started_at: 15.minutes.ago
    )
    Step.create!(workflow: legacy, kind: "grader_collect", position: 0, state: "running")

    result = reconcile(job_id: running.id)

    expect(kind(result, :job_without_active_runtime_work)).to have_attributes(
      recommended_repair_action: "operator_review_state_transition"
    )
  end

  it "does not synchronize terminal WorkUnit ownership during a diagnostic pass" do
    workflow.update_columns(state: "queued", started_at: nil)
    step.update_columns(state: "queued", started_at: nil)
    run.update_columns(state: "queued", started_at: nil)
    unit = workflow.work_unit
    unit.mark_terminal!("cancelled")

    expect {
      reconcile(job_id: job.id, execute_repairs: false)
    }.not_to change { [ workflow.reload.attributes, unit.reload.attributes ] }

    expect(workflow.reload).to be_queued
    expect(unit.reload).to be_cancelled
  end

  it "memoizes the active runtime predicate for each job during a reconcile pass" do
    job.update_columns(state: "queued")
    workflow.update_columns(state: "cancelled", finished_at: 10.minutes.ago)
    step.update_columns(state: "cancelled", finished_at: 10.minutes.ago)
    run.update_columns(state: "cancelled", finished_at: 10.minutes.ago)
    workflow.work_unit.mark_terminal!("cancelled")

    baseline = read_counts { expect(WorkUnits::Ownership.active_for_job?(job)).to be(false) }
    result = nil
    reads = read_counts { result = reconcile(job_id: job.id) }

    expect(result.snapshot.job_ids).to include(job.id)
    expect_no_repeated_reads(baseline, reads)
  end

  it "cancels older active workflows when a newer workflow is already active for the same job" do
    older = workflow
    older_step = step
    older_run = run
    newer = Workflow.create!(
      job: job,
      user: job.user,
      trigger_kind: "ci_failure",
      agent_provider: job.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago
    )
    Step.create!(workflow: newer, kind: "prepare", position: 0, state: "queued")
    job.update_columns(state: "approved")
    older.update_columns(state: "running", started_at: 20.minutes.ago, created_at: 20.minutes.ago)
    older_step.update_columns(state: "running", started_at: 20.minutes.ago)
    older_run.update_columns(state: "running", started_at: 20.minutes.ago, last_heartbeat_at: 20.minutes.ago)
    older_unit = attach_work_unit(older, state: "running")
    newer_unit = attach_work_unit(newer, kind: "ci_failure", state: "queued")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :superseded_active_runtime_work)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_superseded_active_workflow"
    )
    expect(plan(result, :cancel_superseded_active_workflow)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: older.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_superseded_active_workflow, older))
    expect(older.reload).to be_cancelled
    expect(older.artifact("cancelled_reason")).to eq(Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON)
    expect(older_unit.reload).to have_attributes(
      state: "cancelled",
      preemption_reason: Workflow::SUPERSEDED_BY_NEWER_WORKFLOW_REASON,
      preempted_by_work_unit_id: newer_unit.id
    )
    expect(older_unit.work_intent.reload).to be_cancelled
    expect(older_step.reload).to be_cancelled
    expect(older_run.reload).to be_cancelled
    expect(newer.reload).to be_queued
    expect(job.reload).to be_approved

    newer_unit.mark_terminal!("succeeded")
    newer.update_columns(state: "succeeded", finished_at: Time.current)
    job.update_columns(state: "queued")

    expect {
      expect(WorkIntents::JobWakeup.call(job.reload)).to be(false)
    }.not_to change { WorkUnit.count }
  end

  it "does not supersede active feedback with a blocked system rebase" do
    feedback = workflow
    feedback.update_columns(trigger_kind: "chat_feedback", state: "running", started_at: 20.minutes.ago, created_at: 20.minutes.ago)
    step.update_columns(state: "running", started_at: 20.minutes.ago)
    run.update_columns(trigger_kind: "chat_feedback", state: "running", started_at: 20.minutes.ago, last_heartbeat_at: 1.minute.ago)
    attach_work_unit(feedback, kind: "chat_feedback", state: "running")
    rebase = RebaseWorkflowSelector.instantiate(job: job)
    rebase.work_unit.block!(
      reason: WorkUnits::Gates::PatientRebase::REASON,
      blocked_until: 1.minute.from_now,
      details: { "blocking_workflow_id" => feedback.id }
    )

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :superseded_active_runtime_work)).to be_nil
    expect(feedback.reload).to be_running
    expect(rebase.reload).to be_queued
  end

  it "does not treat auxiliary visual diff workflows as superseding primary job work" do
    primary = workflow
    primary_step = step
    primary_run = run
    visual_diff = Workflow.create!(
      job: job,
      user: job.user,
      trigger_kind: "visual_diff",
      agent_provider: job.agent_provider,
      state: "queued",
      created_at: 5.minutes.ago
    )
    Step.create!(workflow: visual_diff, kind: "implement", position: 0, state: "queued")
    job.update_columns(state: "running")
    primary.update_columns(state: "running", started_at: 20.minutes.ago, created_at: 20.minutes.ago)
    primary_step.update_columns(state: "running", started_at: 20.minutes.ago)
    primary_run.update_columns(state: "running", started_at: 20.minutes.ago, last_heartbeat_at: 1.minute.ago)
    attach_work_unit(primary, state: "running")
    attach_work_unit(visual_diff, kind: "visual_diff", state: "queued")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :superseded_active_runtime_work)).to be_nil
    expect(plan(result, :cancel_superseded_active_workflow)).to be_nil
    expect(primary.reload).to be_running
    expect(visual_diff.reload).to be_queued
  end

  it "cancels active workflows that conflict with an Epic-wide workflow" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    keeper_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 201)
    conflict_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 202)
    keeper = Workflow.create!(job: keeper_job, trigger_kind: "stack_rebase")
    keeper_step = Step.create!(workflow: keeper, kind: "stack_agent_rebase", position: 0)
    keeper_run = Run.create!(job: keeper_job, step: keeper_step, trigger_kind: "stack_rebase", agent_provider: "claude")
    keeper.update_columns(state: "running", started_at: 2.minutes.ago, created_at: 2.minutes.ago)
    keeper_step.update_columns(state: "running", started_at: 2.minutes.ago)
    keeper_run.update_columns(state: "running", started_at: 2.minutes.ago, last_heartbeat_at: Time.current)

    conflict = Workflow.create!(job: conflict_job, trigger_kind: "initial")
    conflict_step = Step.create!(workflow: conflict, kind: "implement", position: 0)
    conflict_run = Run.create!(job: conflict_job, step: conflict_step, trigger_kind: "initial", agent_provider: "claude")
    conflict.update_columns(state: "running", started_at: 1.minute.ago, created_at: 1.minute.ago)
    conflict_step.update_columns(state: "running", started_at: 1.minute.ago)
    conflict_run.update_columns(state: "running", started_at: 1.minute.ago, last_heartbeat_at: Time.current)
    keeper_unit = attach_work_unit(keeper, kind: "stack_rebase", state: "running")
    conflict_unit = attach_work_unit(conflict, state: "running")

    result = reconcile_and_execute

    expect(kind(result, :epic_workflow_conflict)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_epic_workflow_conflict"
    )
    expect(plan(result, :cancel_epic_workflow_conflict)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: conflict.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_epic_workflow_conflict, conflict))
    expect(keeper.reload).to be_running
    expect(conflict.reload).to be_cancelled
    expect(conflict_unit.reload).to have_attributes(
      state: "cancelled",
      preemption_reason: EpicWorkflowLock::BLOCK_REASON,
      preempted_by_work_unit_id: keeper_unit.id
    )
    expect(conflict_step.reload).to be_cancelled
    expect(conflict_run.reload).to be_cancelled
  end

  it "releases active locks retained by a terminal WorkUnit" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    lock = unit.work_unit_locks.active.first
    unit.update_columns(state: "succeeded", finished_at: 5.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :terminal_work_unit_active_locks)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "release_terminal_work_unit_locks"
    )
    expect(plan(result, :release_terminal_work_unit_locks)).to have_attributes(
      auto_executable: true,
      target_type: "WorkUnit",
      target_id: unit.id
    )
    # The terminal sync that runs while the reconciler reads a job's active
    # workflows converges this first: TerminalWorkflowSync drives the stale
    # Workflow from its terminal WorkUnit, WorkUnit#mark_terminal! runs again,
    # and WorkIntents::TerminalUnitSync resolves the intent and releases the
    # locks. So this repair is still diagnosed, planned and executed, and
    # correctly reports that it found the work already done. Assert that it ran
    # and that the pass converged, rather than pinning the message of whichever
    # path happened to get there first.
    expect(result.repair_executions.map(&:action)).to include("release_terminal_work_unit_locks")
    expect(lock.reload).not_to be_active
  end

  it "releases a merge lock retained by a terminal WorkUnit" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    merge_lock = unit.work_unit_locks.create!(lock_key: "merge:repository:#{job.repository_id}")
    unit.update_columns(state: "failed", finished_at: 5.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :terminal_work_unit_active_locks).evidence.with_indifferent_access[:active_lock_keys])
      .to include("merge:repository:#{job.repository_id}")
    expect(merge_lock.reload).not_to be_active
  end

  # A finished auto_merge parent with a running landing_validation prefetch
  # child, as LandingValidationPrefetcher leaves them.
  def terminal_parent_with_prefetch_child(parent_state)
    target = Factories.job_record(user: job.user, repository: job.repository, issue_number: 452)
    parent_intent = WorkIntent.create!(
      kind: "auto_merge", state: "requested", repository: target.repository,
      scope_type: "job", scope_id: target.id, actor: target.user, source_type: "spec"
    )
    parent = WorkUnit.create!(
      work_intent: parent_intent, kind: "auto_merge", state: parent_state,
      repository: target.repository, scope_type: "job", scope_id: target.id, finished_at: 5.minutes.ago
    )
    child_intent = WorkIntent.create!(
      kind: "landing_validation", state: "requested", repository: target.repository,
      scope_type: "job", scope_id: target.id, actor: target.user, source_type: "spec"
    )
    child_workflow = Workflow.create!(job: target, trigger_kind: "landing_validation", state: "running")
    child = WorkUnit.create!(
      work_intent: child_intent, kind: "landing_validation", state: "running",
      repository: target.repository, scope_type: "job", scope_id: target.id,
      workflow: child_workflow, parent_work_unit: parent
    )
    child.work_unit_members.create!(job: target, role: "primary")
    [ target, parent, child ]
  end

  # Decided (validation prefetches): LandingValidationPrefetcher starts these
  # to validate the next landing on top of this one's result; a parent that
  # landed is exactly when the next landing reuses them. In production 6 of
  # the 7 cancellations were of this kind.
  it "leaves a landed parent's validation prefetch running" do
    target, parent, child = terminal_parent_with_prefetch_child("succeeded")

    result = reconcile_and_execute(job_id: target.id)

    expect(kind(result, :terminal_work_unit_active_children)).to be_nil
    expect(child.reload).to be_running
    expect(parent.reload).to be_succeeded
  end

  it "cancels active child WorkUnits left behind by terminal parents" do
    target = Factories.job_record(user: job.user, repository: job.repository, issue_number: 451)
    parent_intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      actor: target.user,
      source_type: "spec"
    )
    parent = WorkUnit.create!(
      work_intent: parent_intent,
      kind: "auto_merge",
      state: "failed",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      finished_at: 5.minutes.ago
    )
    child_intent = WorkIntent.create!(
      kind: "landing_validation",
      state: "requested",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      actor: target.user,
      source_type: "spec"
    )
    child_workflow = Workflow.create!(job: target, trigger_kind: "landing_validation", state: "running")
    child = WorkUnit.create!(
      work_intent: child_intent,
      kind: "landing_validation",
      state: "running",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      workflow: child_workflow,
      parent_work_unit: parent
    )
    child.work_unit_members.create!(job: target, role: "primary")

    result = reconcile_and_execute(job_id: target.id)

    expect(kind(result, :terminal_work_unit_active_children)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_terminal_work_unit_active_children"
    )
    expect(plan(result, :cancel_terminal_work_unit_active_children)).to have_attributes(
      auto_executable: true,
      target_type: "WorkUnit",
      target_id: parent.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_terminal_work_unit_active_children, parent))
    expect(parent.reload).to be_failed
    expect(child.reload).to be_cancelled
    expect(child_workflow.reload).to be_cancelled
  end

  it "cancels active WorkUnits that never attached a Workflow" do
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    # bypass_dedup: `job` (Factories.job_with_run) already owns a real active
    # "initial" WorkUnit; this deliberately constructs a second one
    # (never attached to a Workflow) to simulate an orphan row, which
    # active_dedup_key uniqueness  would otherwise reject.
    unit = WorkUnit.new(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )
    unit.save!(validate: false)
    member = unit.work_unit_members.create!(job: job, role: "primary")
    lock = unit.work_unit_locks.create!(lock_key: "spec:orphan-unit:#{unit.id}")

    result = reconcile_and_execute

    expect(kind(result, :active_work_unit_without_workflow)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_active_work_unit_without_workflow"
    )
    expect(plan(result, :cancel_active_work_unit_without_workflow)).to have_attributes(
      auto_executable: true,
      target_type: "WorkUnit",
      target_id: unit.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_active_work_unit_without_workflow, unit))
    expect(unit.reload).to be_cancelled
    expect(unit.preemption_reason).to eq("missing_workflow")
    expect(lock.reload).not_to be_active
    expect(member.reload).to be_present
    expect(intent.reload).to be_requested
  end

  # NY43: an emergency merge runs no Workflow; its unit holds the merge lock
  # for one external call. Left alone while that can still be in flight,
  # released like any orphan once it has outlived it.
  describe "an emergency-land unit" do
    def emergency_unit(started_at:)
      intent = WorkIntent.create!(kind: "emergency_land", state: "requested", repository: job.repository,
        scope_type: "job", scope_id: job.id, actor: job.user, requested_at: started_at)
      unit = WorkUnit.create!(work_intent: intent, kind: "emergency_land", state: "running", repository: job.repository,
        scope_type: "job", scope_id: job.id, started_at: started_at)
      [ unit, unit.work_unit_locks.create!(lock_key: "merge:repository:#{job.repository_id}") ]
    end

    it "is left alone while its merge can still be in flight" do
      unit, lock = emergency_unit(started_at: 1.minute.ago)

      result = reconcile_and_execute

      expect(kind(result, :active_work_unit_without_workflow)).to be_nil
      expect(unit.reload).to be_running
      expect(lock.reload).to be_active
    end

    # The lander may wait the whole merge-lock budget before it even merges;
    # cancelling it then releases the merge lock while its merge is in flight.
    it "is left alone while it may still be waiting out the merge-lock budget and merging" do
      unit, lock = emergency_unit(started_at: (Steps::MergeLockControl::MERGE_LOCK_WAIT + 30.seconds).ago)

      result = reconcile_and_execute

      expect(kind(result, :active_work_unit_without_workflow)).to be_nil
      expect(unit.reload).to be_running
      expect(lock.reload).to be_active
    end

    it "is cancelled, releasing its merge lock, once it has outlived its merge" do
      unit, lock = emergency_unit(started_at: (WorkDefinitions::EmergencyLand::STALE_AFTER + 1.minute).ago)

      reconcile_and_execute

      expect(unit.reload).to be_cancelled
      expect(lock.reload).not_to be_active
    end
  end

  it "finishes stale job-scoped WorkUnits for closed jobs" do
    closed_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 452,
      state: "closed",
      closure_reason: "pr_merged",
      finished_at: 5.minutes.ago
    )
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: closed_job.repository,
      scope_type: "job",
      scope_id: closed_job.id,
      actor: closed_job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "blocked",
      repository: closed_job.repository,
      scope_type: "job",
      scope_id: closed_job.id,
      blocked_reason: "admission_control"
    )
    unit.work_unit_members.create!(job: closed_job, role: "primary")
    lock = unit.work_unit_locks.create!(lock_key: "spec:closed-job-unit:#{unit.id}")

    result = reconcile_and_execute(job_id: closed_job.id)

    expect(kind(result, :closed_job_active_work_unit)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "finish_work_unit_for_closed_job"
    )
    expect(kind(result, :active_work_unit_without_workflow)).to be_nil
    expect(plan(result, :finish_work_unit_for_closed_job)).to have_attributes(
      auto_executable: true,
      target_type: "WorkUnit",
      target_id: unit.id
    )
    expect(result.repair_executions).to include(repair_execution(:finish_work_unit_for_closed_job, unit))
    expect(unit.reload).to be_cancelled
    expect(unit.preemption_reason).to eq("job_closed")
    expect(lock.reload).not_to be_active
  end

  it "lets terminal-workflow cleanup own stale WorkUnits with terminal Workflows" do
    closed_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 453,
      state: "landing"
    )
    terminal_workflow = Workflow.create!(job: closed_job, trigger_kind: "auto_merge", state: "succeeded", finished_at: 5.minutes.ago)
    unit = attach_work_unit(terminal_workflow, kind: "auto_merge", state: "running")
    lock = unit.work_unit_locks.create!(lock_key: "spec:closed-job-terminal-unit:#{unit.id}")
    closed_job.update_columns(state: "closed", closure_reason: "pr_merged", finished_at: 5.minutes.ago)

    result = reconcile_and_execute(job_id: closed_job.id)

    expect(kind(result, :closed_job_active_work_unit)).to be_nil
    expect(unit.reload).to be_succeeded
    expect(lock.reload).not_to be_active
  end

  it "rechecks waiting WorkIntents whose gates now pass" do
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    intent.wait!(reason: "dependency", details: { "blocked_by_job_ids" => [ 123 ] })

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :waiting_work_intent_ready_for_recheck)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "recheck_waiting_work_intent"
    )
    expect(plan(result, :recheck_waiting_work_intent)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    expect(result.snapshot.work_intent_ids).to include(intent.id)
    expect(result.repair_executions).to include(repair_execution(:recheck_waiting_work_intent, intent))
    expect(intent.reload).to have_attributes(state: "requested", wait_reason: nil)
  end

  it "clears stale waits when a WorkIntent already has an active WorkUnit" do
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    intent.wait!(reason: "dependency", details: { "blocked_by_job_ids" => [ 123 ] })
    # bypass_dedup: see the comment above — `workflow` already has a real
    # active WorkUnit under a different intent; this simulates a second
    # active unit under `intent` specifically.
    unit = WorkUnit.new(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow
    )
    unit.save!(validate: false)
    unit.work_unit_members.create!(job: job, role: "primary")

    result = reconcile_and_execute(work_intent_id: intent.id)

    # One classification per stale wait: production planned both this repair
    # and recheck_waiting_work_intent for the same intent in one pass, and the
    # second was always skipped as "not waiting".
    expect(kind(result, :waiting_work_intent_ready_for_recheck)).to be_nil
    expect(kind(result, :waiting_work_intent_with_active_unit)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_waiting_work_intent_active_unit"
    )
    expect(plan(result, :clear_waiting_work_intent_active_unit)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    expect(result.repair_executions).to include(repair_execution(:clear_waiting_work_intent_active_unit, intent))
    expect(intent.reload).to have_attributes(state: "requested", wait_reason: nil, wait_details: {})
  end

  # The dispatcher sets the stack block from JobStackResolver, which can still
  # say "not ready" after the Job's dependencies are satisfied for execution
  # (a same-Epic parent approved but without a branch to stack on). The
  # reconciler judged the block stale from dependencies alone and kept starting
  # a Workflow the dispatcher kept refusing (~200 refusals in 9 hours).
  it "keeps a stack start block while the stack resolver still says not ready" do
    stacked_job = Factories.job_record(state: "queued")
    stacked = WorkUnits::Launcher.instantiate(kind: "initial", job: stacked_job)
    stacked.update_columns(created_at: 2.hours.ago, updated_at: 2.hours.ago)
    StepDispatcher.record_start_blocked!(stacked, StepDispatcher::STACK_BLOCK_REASON, backoff: StepDispatcher::START_BLOCKED_BACKOFF)
    stacked.update!(artifacts: stacked.artifacts.except("start_blocked_next_check_at"))
    expect(stacked_job.dependencies_satisfied_for_execution?).to be(true)
    allow_any_instance_of(JobStackResolver).to receive(:resolve!).and_return(
      JobStackResolver::Result.new(ready: false, reason: JobStackResolver::STACK_BLOCK_REASON, parent: nil, blocker: {}, artifacts: {})
    )

    result = reconcile(job_id: stacked_job.id)

    kinds = result.issues.map(&:kind)
    expect(kinds).not_to include("stale_dependency_start_block")
    first_run = result.issues.find { |issue| issue.kind == "queued_workflow_without_first_run" }
    expect(first_run&.recommended_repair_action).not_to eq("start_workflow")
  end

  # The grace period counted from the Step's creation, and a Workflow creates
  # every Step up front. So a Step created hours earlier was flagged in the
  # seconds between its upstream finishing and the dispatcher creating its
  # Run; in production every such resume was then skipped ("Step is running,
  # not queued"). Nothing is stranded until the upstream handoff has also been
  # settled for the grace period.
  it "does not flag a queued Step whose upstream only just finished, and does once it has settled" do
    handoff_job = Factories.job_record(state: "running")
    handoff = WorkUnits::Launcher.instantiate(kind: "initial", job: handoff_job)
    handoff.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = handoff.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 2.seconds.ago)
    second.update_columns(state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)

    expect(reconcile(job_id: handoff_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")

    first.update_columns(finished_at: (described_class::ORPHAN_RUN_GRACE_PERIOD * 2).ago)

    expect(reconcile(job_id: handoff_job.id).issues.map(&:kind)).to include("queued_step_without_run")
  end

  # An operator pause holds the next phase on purpose. Flagging the held Step
  # as "queued without a Run" produced a resume the executor refused on every
  # reconcile pass (production: one paused rebase, ~500 refusals in 9 hours).
  it "does not flag a queued Step held by a manual pause" do
    paused_job = Factories.job_record(state: "running")
    paused = WorkUnits::Launcher.instantiate(kind: "initial", job: paused_job)
    paused.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = paused.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)
    paused.work_unit.block!(reason: "manual_pause", details: { "phase_step_id" => second.id })

    result = reconcile(job_id: paused_job.id)

    expect(result.issues.map(&:kind)).not_to include("queued_step_without_run")
  end

  # Any gate that blocks with a retry time has already scheduled its own
  # recheck. Production: a ci_repair_safety block drew 437 refused resumes in
  # nine hours, each re-running the gate and pushing blocked_until forward
  # (Agreement.gated_after_skips_due). Once the recheck is overdue the
  # reconciler is the net again.
  it "does not flag a queued Step whose gate recheck is still due, and does once it is overdue" do
    gated_job = Factories.job_record(state: "running")
    gated = WorkUnits::Launcher.instantiate(kind: "initial", job: gated_job)
    gated.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = gated.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)
    gated.work_unit.block!(reason: "ci_repair_safety", blocked_until: 4.minutes.from_now, details: { "phase_step_id" => second.id })

    expect(reconcile(job_id: gated_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")

    gated.work_unit.update_columns(blocked_until: 1.minute.ago)

    expect(reconcile(job_id: gated_job.id).issues.map(&:kind)).to include("queued_step_without_run")
  end

  # Regression: a low-usage provider pause blocked a merge train's WorkUnit
  # for a day in front of its grader_collect, after every grader had finished.
  # The pause does not gate a started Workflow's non-agentic Step, so that
  # block is no deliberate wait for it; it still is for an agentic Step.
  it "flags a non-agentic Step behind a provider-availability block, but not an agentic one" do
    held_job = Factories.job_record(state: "running")
    held = WorkUnits::Launcher.instantiate(kind: "initial", job: held_job)
    held.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = held.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    first.runs.create!(job: held_job, trigger_kind: "initial", state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(kind: "grader_collect", state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)
    held.work_unit.block!(
      reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_until: 1.day.from_now,
      details: { "phase_step_id" => second.id }
    )

    issue = kind(reconcile(job_id: held_job.id), :queued_step_without_run)
    expect(issue).to have_attributes(recommended_repair_action: "resume_queued_step")
    expect(issue.affected_ids).to include(step_ids: [ second.id ])

    second.update_columns(kind: "implement")
    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")
  end

  # Regression: a started Codex merge train's landing fix sat behind a
  # low-usage Codex pause until the next day's usage reset, though the
  # owner's routing rules send work to Claude while Codex is under 25% and
  # Claude was available. A block the routed step would not be held by is no
  # deliberate wait, so the stranded step is resumed -- on Claude.
  it "flags and resumes an agentic Step behind a provider block when routing sends it to an available provider" do
    owner = Factories.user(agent_provider: "codex", claude_oauth_token: "sk-ant-oat01-abc", codex_auth_mode: "api_key", codex_api_key: "sk-test")
    owner.update!(provider_availability_pause_thresholds: { "codex" => 10 })
    held_job = Factories.job_record(state: "running", user: owner, repository: Factories.repository(user: owner))
    held = WorkUnits::Launcher.instantiate(kind: "initial", job: held_job)
    held.update_columns(state: "running", started_at: 2.hours.ago, agent_provider: "codex")
    first, second = held.steps.order(:position).first(2)
    first.update_columns(kind: "implement", state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    first.runs.create!(job: held_job, trigger_kind: "initial", agent_provider: "codex", state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(kind: "landing_fix", state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)
    held.work_unit.block!(
      reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_until: 1.day.from_now,
      details: { "phase_step_id" => second.id }
    )
    allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
    allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
    allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
      if provider == "codex"
        { provider: "codex", state: "available", usage: { remaining_percent: 7.0, observed_at: Time.current.iso8601 } }
      else
        { provider: provider, state: "available" }
      end
    end
    route = ->(position, providers, conditions = {}) do
      ProviderRoutingRule.create!(
        scope_type: "user", scope_id: owner.id, position: position,
        trigger: { type: "default" }, conditions: conditions,
        action: { type: "route", strategy: "fallback_order", candidates: providers.map { |provider| { provider: provider } } }
      )
    end

    # Single-provider routing: the pause really holds the step.
    single = route.call(1, %w[codex])
    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")

    single.destroy!
    route.call(1, %w[claude codex], { usage: { provider: "codex", remaining_percent_less_than: 25 } })
    route.call(2, %w[codex claude])
    issue = kind(reconcile(job_id: held_job.id), :queued_step_without_run)
    expect(issue).to have_attributes(recommended_repair_action: "resume_queued_step")
    expect(issue.affected_ids).to include(step_ids: [ second.id ])

    reconcile_and_execute(job_id: held_job.id)

    expect(second.reload.runs.sole.agent_provider).to eq("claude")
    expect(held.reload.agent_provider).to eq("codex")
    expect(held.work_unit.reload).not_to be_blocked
  end

  # Grader fan-out admission holds ready graders back until fleet capacity
  # frees up. Production: a 100-grader fan-out drew 44 "no Run was created"
  # errors in one pass while its graders were being released steadily.
  it "does not flag a grader held by fan-out admission until the admission goes stale" do
    held_job = Factories.job_record(state: "running")
    held = WorkUnits::Launcher.instantiate(kind: "initial", job: held_job)
    held.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = held.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(kind: "grader", state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago)
    admission = ->(decided_at) do
      held.update!(artifacts: held.artifacts.merge(
        "grader_fanout_admission" => {
          "reason" => "grader_capacity_saturated",
          "ready_count" => 2,
          "released_count" => 0,
          "decided_at" => decided_at.iso8601,
          "deferred_at" => 30.minutes.ago.iso8601
        }
      ))
    end

    admission.call(30.seconds.ago)
    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")

    admission.call(10.minutes.ago)
    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).to include("queued_step_without_run")
  end

  # A Step reopened after a transient provider error waits out its backoff;
  # resuming it early would rerun it into the same outage.
  it "does not flag a step waiting out a provider retry backoff until the backoff passes" do
    held_job = Factories.job_record(state: "running")
    held = WorkUnits::Launcher.instantiate(kind: "initial", job: held_job)
    held.update_columns(state: "running", started_at: 2.hours.ago)
    first, second = held.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago,
                          details: second.details.to_h.merge(StepDispatcher::RETRY_NOT_BEFORE_DETAIL => 2.minutes.from_now.iso8601))

    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")

    second.update_columns(details: second.details.to_h.merge(StepDispatcher::RETRY_NOT_BEFORE_DETAIL => 1.minute.ago.iso8601))
    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).to include("queued_step_without_run")
  end

  # A Step reopened for a retry keeps its earlier attempt's terminal Runs, so
  # "no Run was created" must mean "no Run since the reopen". Otherwise a
  # reopened Step whose scheduled resume never created its Run was skipped by
  # every check: queued_step_without_run wanted no Runs at all, and
  # A finishing Run propagates to its Step a moment after it commits. The
  # classifier flagged the Step inside that gap: in production twenty
  # reconcile_step_from_terminal_run plans in sixteen hours were all skipped
  # as "Step is succeeded, not active". A Step is stranded only once its last
  # Run has been finished for the grace period.
  it "does not flag a running Step whose last Run only just finished, and does once it has settled" do
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    run.update_columns(state: "succeeded", started_at: 10.minutes.ago, last_heartbeat_at: 5.seconds.ago,
                       finished_at: 2.seconds.ago)

    expect(kind(reconcile(workflow_id: workflow.id), :running_step_with_terminal_runs)).to be_nil

    run.update_columns(finished_at: (described_class::ORPHAN_RUN_GRACE_PERIOD * 2).ago)

    expect(kind(reconcile(workflow_id: workflow.id), :running_step_with_terminal_runs)).to be_present
  end

  # running_step_with_terminal_runs leaves a reopened Step to its retry.
  def reopened_step_after_backoff(state: "failed")
    held_job = Factories.job_record(state: "running")
    held = WorkUnits::Launcher.instantiate(kind: "initial", job: held_job)
    held.update_columns(state: "running", started_at: 2.hours.ago)
    held.work_unit.mark_running!
    first, second = held.steps.order(:position).first(2)
    first.update_columns(state: "succeeded", started_at: 2.hours.ago, finished_at: 1.hour.ago)
    second.update_columns(state: "queued", created_at: 2.hours.ago, updated_at: 2.hours.ago, started_at: nil, finished_at: nil,
                          details: second.details.to_h.merge(StepDispatcher::RETRY_NOT_BEFORE_DETAIL => 20.minutes.ago.iso8601))
    second.runs.create!(job: held_job, user: held_job.user, trigger_kind: held.trigger_kind, agent_provider: held.agent_provider,
                        state: state, created_at: 40.minutes.ago, started_at: 40.minutes.ago, finished_at: 30.minutes.ago)
    StateTransition.create!(subject: second, from_state: "failed", to_state: "queued", event_name: "reopen",
                            source: "aasm", created_at: 29.minutes.ago)
    [ held_job, second ]
  end

  it "flags a reopened Step whose resume never created its Run" do
    held_job, second = reopened_step_after_backoff

    result = reconcile(job_id: held_job.id)

    expect(kind(result, :queued_step_without_run)).to have_attributes(affected_ids: include(step_ids: [ second.id ]))
    expect(kind(result, :running_step_with_terminal_runs)).to be_nil
  end

  it "resumes a reopened Step whose resume never created its Run" do
    held_job, second = reopened_step_after_backoff
    before = second.runs.pluck(:id)

    reconcile_and_execute(job_id: held_job.id)

    expect(second.reload.runs.where.not(id: before)).to exist
  end

  # The projection reads a reopened Step from its latest terminal Run, so a
  # Workflow whose last Step is reopened and still awaiting its Run has no
  # projected-active Step. It is waiting for that Run, not finished.
  it "resumes a reopened last Step rather than finishing its Workflow from the old Run" do
    held_job, second = reopened_step_after_backoff
    workflow = second.workflow
    workflow.steps.where("position > ?", second.position).delete_all
    second.update_columns(next_step_id: nil)
    before = second.runs.pluck(:id)

    result = reconcile_and_execute(job_id: held_job.id)

    expect(kind(result, :running_workflow_without_active_descendants)).to be_nil
    expect(workflow.reload).to be_running
    expect(second.reload.runs.where.not(id: before)).to exist
  end

  # The same reopened Step, but the failure's cleanup cancelled the tail after
  # it (the Step's own resume revives it). Finishing the Workflow from its
  # terminal descendants read the cancelled tail as the outcome and failed the
  # Workflow under the retry.
  it "never fails a Workflow whose reopened Step is still awaiting its Run behind a cancelled tail" do
    held_job, second = reopened_step_after_backoff
    workflow = second.workflow
    workflow.steps.where("position > ?", second.position).update_all(
      state: "cancelled", finished_at: 1.hour.ago, cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    # Its provider backoff is still running, so its resume is not due yet.
    second.update_columns(details: second.details.to_h.merge(StepDispatcher::RETRY_NOT_BEFORE_DETAIL => 10.minutes.from_now.iso8601))

    reconcile_and_execute(job_id: held_job.id)

    expect(workflow.reload).not_to be_failed
  end

  it "waits for a just-reopened Step's own resume before flagging it" do
    held_job, second = reopened_step_after_backoff
    StateTransition.where(subject: second, event_name: "reopen").update_all(created_at: 10.seconds.ago)

    expect(reconcile(job_id: held_job.id).issues.map(&:kind)).not_to include("queued_step_without_run")
  end

  # ChatFeedback, Rebase and StackRebase deliberately materialize behind the
  # Job lock (materialize_behind_active_lock?) and wait their turn. That is two
  # active Workflows by design; the newer one is waiting, not superseding.
  it "does not cancel a running Workflow for feedback queued behind its Job lock" do
    feedback_job = Factories.job_record(state: "running")
    running = WorkUnits::Launcher.instantiate(kind: "initial", job: feedback_job)
    running.update_columns(state: "running", started_at: 5.minutes.ago)
    running.work_unit.mark_running!
    queued_feedback = WorkUnits::Launcher.instantiate(kind: "chat_feedback", job: feedback_job)
    expect(queued_feedback).to be_queued
    expect(queued_feedback.work_unit).to be_active

    result = reconcile_and_execute(job_id: feedback_job.id)

    expect(result.issues.map(&:kind)).not_to include("superseded_active_runtime_work")
    expect(running.reload).to be_running
  end

  # JobWakeup deliberately parks a dependent Job's intent as waiting on its
  # dependency while the queued Workflow's WorkUnit already exists. Clearing
  # that justified wait made the reconciler and JobWakeup undo each other on
  # every periodic pass. formal/SyrusModel/Agreement.lean proves the fixed
  # classifier agrees with JobWakeup and converges.
  it "leaves a justified dependency wait alone when the intent already has an active WorkUnit" do
    blocker = Factories.job_record(user: job.user, repository: job.repository, state: "queued")
    dependent = Factories.job_record(user: job.user, repository: job.repository, state: "queued")
    JobDependency.create!(job: dependent, depends_on_job: blocker, source: "manual")
    dependent_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: dependent)
    intent = dependent_workflow.work_unit.work_intent
    WorkIntents::JobWakeup.call(dependent)
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "dependency")
    expect(dependent_workflow.work_unit.reload).to be_active

    result = reconcile_and_execute

    expect(result.issues.map(&:kind)).not_to include("waiting_work_intent_with_active_unit")
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "dependency")

    expect { WorkIntents::JobWakeup.call(dependent) }.not_to change { intent.reload.attributes.except("updated_at") }
  end

  it "relaunches provider-blocked WorkUnits when the Job now resolves to another provider" do
    job.update!(agent_provider: "claude", job_provider_setting: "codex", state: "running")
    workflow.update!(agent_provider: "claude", state: "running", started_at: 5.minutes.ago)
    step.update!(state: "succeeded", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
    run.update!(
      state: "succeeded",
      agent_provider: "claude",
      started_at: 5.minutes.ago,
      finished_at: 4.minutes.ago
    )
    unit = attach_work_unit(
      workflow,
      state: "blocked",
      blocked_reason: WorkUnits::Gates::ProviderAvailability::REASON,
      blocked_until: 1.day.from_now
    )

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :stale_provider_blocked_work_unit)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "relaunch_stale_provider_blocked_work_unit"
    )
    expect(plan(result, :relaunch_stale_provider_blocked_work_unit)).to have_attributes(
      auto_executable: true,
      target_type: "WorkUnit",
      target_id: unit.id
    )
    expect(workflow.reload).to be_cancelled
    expect(unit.reload).to have_attributes(state: "cancelled", preemption_reason: WorkUnits::StaleProviderRelauncher::PREEMPTION_REASON)
    relaunched = job.workflows.order(:id).last
    expect(relaunched).not_to eq(workflow)
    expect(relaunched.agent_provider).to eq("codex")
    expect(relaunched.work_unit.work_intent).to eq(unit.work_intent)
  end

  it "does not recheck waiting WorkIntents while their gates still block" do
    blocker = Factories.job_record(user: job.user, repository: job.repository, state: "implemented", issue_number: 123)
    JobDependency.create!(job: job, depends_on_job: blocker, source: "manual")
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    intent.wait!(reason: "dependency", details: { "blocked_by_job_ids" => [ blocker.id ] })

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :waiting_work_intent_ready_for_recheck)).to be_nil
    expect(intent.reload).to have_attributes(state: "waiting", wait_reason: "dependency")
  end

  it "launches requested WorkIntents whose gates pass but have no active WorkUnit" do
    target = Factories.job_record(user: job.user, repository: job.repository, issue_number: 501)
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      actor: target.user,
      source_type: "spec"
    )

    result = reconcile_and_execute(work_intent_id: intent.id)

    expect(kind(result, :requested_work_intent_without_active_unit)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "launch_requested_work_intent"
    )
    expect(plan(result, :launch_requested_work_intent)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    unit = intent.reload.work_units.first
    expect(unit).to be_present
    expect(unit.workflow).to be_present
    expect(unit.work_unit_members.pluck(:job_id)).to eq([ target.id ])
    expect(result.repair_executions).to include(repair_execution(:launch_requested_work_intent, intent))
  end

  it "wakes the landing dispatcher for requested landing-owned WorkIntents instead of launching them directly" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    first = Factories.job_record(user: job.user, repository: job.repository, epic: epic, state: "approved", issue_number: 601)
    second = Factories.job_record(user: job.user, repository: job.repository, epic: epic, state: "approved", issue_number: 602)
    train = MergeTrain.create!(epic: epic, repository: job.repository, base_branch: "main")
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)
    old_workflow = WorkUnits::Launcher.instantiate(kind: "merge_train", job: second, artifacts: { "merge_train_id" => train.id })
    old_intent = old_workflow.work_unit.work_intent
    old_unit = old_workflow.work_unit
    old_workflow.update!(state: "cancelled", finished_at: 5.minutes.ago)
    old_unit.mark_terminal!("cancelled")

    expect {
      @result = reconcile_and_execute(work_intent_id: old_intent.id)
    }.not_to change { Workflow.count }
    result = @result

    expect(kind(result, :requested_work_intent_without_active_unit)).to be_nil
    expect(kind(result, :dispatcher_owned_work_intent_without_active_unit)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "wake_dispatcher_for_requested_work_intent"
    )
    expect(plan(result, :wake_dispatcher_for_requested_work_intent)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: old_intent.id
    )
    expect(old_intent.reload.work_units.order(:id).last).to eq(old_unit)
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(LandingQueueProcessorJob)
    expect(result.repair_executions).to include(repair_execution(:wake_dispatcher_for_requested_work_intent, old_intent))
  end

  it "does not launch requested WorkIntents that already have active WorkUnits" do
    target = Factories.job_record(user: job.user, repository: job.repository, issue_number: 502)
    intent = WorkIntent.create!(
      kind: "initial",
      state: "requested",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      actor: target.user,
      source_type: "spec"
    )
    workflow = Workflow.create!(job: target, trigger_kind: "initial", state: "running")
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "running",
      repository: target.repository,
      scope_type: "job",
      scope_id: target.id,
      workflow: workflow
    )
    unit.work_unit_members.create!(job: target, role: "primary")

    result = reconcile_and_execute(work_intent_id: intent.id)

    expect(kind(result, :requested_work_intent_without_active_unit)).to be_nil
    expect(intent.reload.work_units.count).to eq(1)
  end

  it "satisfies requested WorkIntents left behind by succeeded WorkUnits" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    unit.update_columns(state: "succeeded", finished_at: 5.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :succeeded_work_unit_unsatisfied_intent)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "satisfy_work_intent_from_succeeded_work_unit"
    )
    expect(plan(result, :satisfy_work_intent_from_succeeded_work_unit)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    # The terminal sync that runs while the reconciler reads a job's active
    # workflows converges this first: TerminalWorkflowSync drives the stale
    # Workflow from its terminal WorkUnit, WorkUnit#mark_terminal! runs again,
    # and WorkIntents::TerminalUnitSync resolves the intent and releases the
    # locks. So this repair is still diagnosed, planned and executed, and
    # correctly reports that it found the work already done. Assert that it ran
    # and that the pass converged, rather than pinning the message of whichever
    # path happened to get there first.
    expect(result.repair_executions.map(&:action)).to include("satisfy_work_intent_from_succeeded_work_unit")
    expect(intent.reload).to be_satisfied
  end

  it "does not satisfy a WorkIntent from a succeeded WorkUnit while another sibling WorkUnit remains active" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    # update! (not update_columns) so active_dedup_key  clears
    # via the model callback — otherwise it would collide with the
    # still-active sibling unit created below.
    unit.update!(state: "succeeded", finished_at: 5.minutes.ago)
    WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )

    result = reconcile_and_execute

    expect(kind(result, :succeeded_work_unit_unsatisfied_intent)).to be_nil
    expect(intent.reload).to be_requested
  end

  it "cancels requested WorkIntents left behind by superseded WorkUnits" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    unit.update_columns(
      state: "cancelled",
      preemption_reason: Workflow::SUPERSEDED_BY_REBASE_REASON,
      finished_at: 5.minutes.ago
    )

    result = reconcile_and_execute

    expect(kind(result, :superseded_work_unit_uncancelled_intent)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_work_intent_from_superseded_work_unit"
    )
    expect(plan(result, :cancel_work_intent_from_superseded_work_unit)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    # The terminal sync that runs while the reconciler reads a job's active
    # workflows converges this first: TerminalWorkflowSync drives the stale
    # Workflow from its terminal WorkUnit, WorkUnit#mark_terminal! runs again,
    # and WorkIntents::TerminalUnitSync resolves the intent and releases the
    # locks. So this repair is still diagnosed, planned and executed, and
    # correctly reports that it found the work already done. Assert that it ran
    # and that the pass converged, rather than pinning the message of whichever
    # path happened to get there first.
    expect(result.repair_executions.map(&:action)).to include("cancel_work_intent_from_superseded_work_unit")
    expect(intent.reload).to be_cancelled
  end

  it "does not cancel a WorkIntent from a superseded WorkUnit while another sibling WorkUnit remains active" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    # update! (not update_columns) so active_dedup_key  clears
    # via the model callback — otherwise it would collide with the
    # still-active sibling unit created below.
    unit.update!(
      state: "cancelled",
      preemption_reason: Workflow::SUPERSEDED_BY_REBASE_REASON,
      finished_at: 5.minutes.ago
    )
    WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )

    result = reconcile_and_execute

    expect(kind(result, :superseded_work_unit_uncancelled_intent)).to be_nil
    expect(intent.reload).to be_requested
  end

  # The terminal sync settles an intent from the unit that finished last. The
  # backstops looked at every terminal unit, so an older success and a newer
  # failure were both flagged and the first repair to run won
  # (Agreement.mixed_before_flags_both).
  it "settles an intent with mixed unit outcomes from its latest unit only" do
    workflow = job.latest_workflow
    old_unit = workflow.work_unit
    intent = old_unit.work_intent
    old_unit.update_columns(state: "succeeded", finished_at: 2.hours.ago)
    retry_unit = WorkUnit.create!(
      work_intent: intent, kind: old_unit.kind, state: "failed",
      repository: job.repository, scope_type: "job", scope_id: job.id,
      started_at: 1.hour.ago, finished_at: 30.minutes.ago
    )
    retry_unit.work_unit_members.create!(job: job, role: "primary")
    intent.update_columns(state: "requested")

    result = reconcile(job_id: job.id)

    expect(kind(result, :succeeded_work_unit_unsatisfied_intent)).to be_nil
    expect(kind(result, :failed_work_unit_unfailed_intent)).to be_present
  end

  it "fails requested WorkIntents left behind by failed WorkUnits" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    unit.update_columns(state: "failed", finished_at: 5.minutes.ago)

    result = reconcile_and_execute

    expect(kind(result, :failed_work_unit_unfailed_intent)).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_work_intent_from_failed_work_unit"
    )
    expect(plan(result, :fail_work_intent_from_failed_work_unit)).to have_attributes(
      auto_executable: true,
      target_type: "WorkIntent",
      target_id: intent.id
    )
    # The terminal sync that runs while the reconciler reads a job's active
    # workflows converges this first: TerminalWorkflowSync drives the stale
    # Workflow from its terminal WorkUnit, WorkUnit#mark_terminal! runs again,
    # and WorkIntents::TerminalUnitSync resolves the intent and releases the
    # locks. So this repair is still diagnosed, planned and executed, and
    # correctly reports that it found the work already done. Assert that it ran
    # and that the pass converged, rather than pinning the message of whichever
    # path happened to get there first.
    expect(result.repair_executions.map(&:action)).to include("fail_work_intent_from_failed_work_unit")
    expect(intent.reload).to be_failed
  end

  it "does not fail a WorkIntent from a failed WorkUnit while another sibling WorkUnit remains active" do
    workflow = job.latest_workflow
    unit = workflow.work_unit
    intent = unit.work_intent
    # update! (not update_columns) so active_dedup_key  clears
    # via the model callback — otherwise it would collide with the
    # still-active sibling unit created below.
    unit.update!(state: "failed", finished_at: 5.minutes.ago)
    WorkUnit.create!(
      work_intent: intent,
      kind: "initial",
      state: "queued",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id
    )

    result = reconcile_and_execute

    expect(kind(result, :failed_work_unit_unfailed_intent)).to be_nil
    expect(intent.reload).to be_requested
  end

  it "retries a queued Job whose latest workflow was cancelled by a cleared Epic-wide workflow conflict" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    epic.update!(state: "in_progress")
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 205, agent_provider: "claude")
    child.update!(epic: epic)
    cancelled = child.latest_workflow
    first_step = cancelled.first_step
    first_run = first_step.runs.first

    cancelled.update!(
      artifacts: {
        "cancelled_reason" => EpicWorkflowLock::BLOCK_REASON,
        "cancelled_details" => {
          "keeper_workflow_id" => 123_456,
          "keeper_trigger_kind" => "stack_rebase"
        }
      }
    )
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_step.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_run.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")

    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_epic_workflow_conflict)).to have_attributes(
        recommended_repair_action: "retry_job_after_epic_workflow_conflict",
        safe_to_auto_repair: true
      )
      expect(plan(result, :retry_job_after_epic_workflow_conflict)).to have_attributes(
        target_type: "Job",
        target_id: child.id,
        auto_executable: true
      )
      expect(result.repair_executions).to include(repair_execution(:retry_job_after_epic_workflow_conflict, child))
    }.to change { child.workflows.where(trigger_kind: "retry").count }.by(1)

    retry_workflow = child.reload.latest_workflow
    expect(retry_workflow.trigger_kind).to eq("retry")
    expect(retry_workflow.artifact("retry_reason")).to eq("epic_workflow_conflict_recovered")
    expect(retry_workflow.artifact("cancelled_workflow_id")).to eq(cancelled.id)
    expect(retry_workflow.state).to be_in(%w[queued running])
  end

  it "retries a queued Job whose latest workflow was cancelled at start by a cleared Epic-wide workflow conflict" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    epic.update!(state: "in_progress")
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 205, agent_provider: "claude")
    child.update!(epic: epic)
    cancelled = child.latest_workflow

    cancelled.update!(artifacts: { "start_cancelled_reason" => EpicWorkflowLock::BLOCK_REASON })
    cancelled.update_columns(state: "cancelled", finished_at: 20.minutes.ago)
    cancelled.steps.update_all(state: "cancelled", finished_at: 20.minutes.ago)
    cancelled.runs.update_all(state: "cancelled", finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")

    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_epic_workflow_conflict)).to have_attributes(
        recommended_repair_action: "retry_job_after_epic_workflow_conflict",
        safe_to_auto_repair: true
      )
      expect(result.repair_executions).to include(repair_execution(:retry_job_after_epic_workflow_conflict, child))
    }.to change { child.workflows.where(trigger_kind: "retry").count }.by(1)

    expect(child.reload.latest_workflow.artifact("retry_reason")).to eq("epic_workflow_conflict_recovered")
  end

  it "does not retry a queued Job after an Epic-wide conflict while active WorkUnit ownership exists" do
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 205, agent_provider: "claude")
    cancelled = child.latest_workflow
    cancelled.update!(
      artifacts: {
        "cancelled_reason" => EpicWorkflowLock::BLOCK_REASON,
        "cancelled_details" => { "keeper_workflow_id" => 123_456 }
      }
    )
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    cancelled.steps.update_all(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    cancelled.runs.update_all(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")
    active_work_unit_for(child, kind: "chat_feedback")

    result = reconcile(job_id: child.id)

    expect(kind(result, :queued_job_after_epic_workflow_conflict)).to be_nil
    expect(plan(result, :retry_job_after_epic_workflow_conflict)).to be_nil
  end

  it "restarts queued chat feedback after a cleared Epic-wide workflow conflict" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    epic.update!(state: "in_progress")
    parent = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 205,
      state: "implemented",
      epic: epic,
      branch_name: "syrus/direct-parent",
      pr_number: 905
    )
    parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "parent-head")
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 206, agent_provider: "claude")
    child.update!(epic: epic, parent_job: parent)
    child.dependencies.delete_all
    JobDependency.create!(job: child, depends_on_job: parent, source: "manual", satisfaction_mode: "success")
    child.latest_workflow.update_columns(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)
    child.latest_workflow.steps.update_all(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)
    child.latest_workflow.runs.update_all(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)

    cancelled = Workflows::ChatFeedback.instantiate(
      job: child,
      artifacts: {
        "chat_feedback" => "Please address the dock layout feedback.",
        "feedback_source" => { "chat_session_id" => 136 },
        "cancelled_reason" => EpicWorkflowLock::BLOCK_REASON,
        "cancelled_details" => {
          "keeper_workflow_id" => 123_456,
          "keeper_trigger_kind" => "stack_rebase"
        }
      }
    )
    first_step = cancelled.first_step
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_step.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")

    retry_count = child.workflows.where(trigger_kind: "retry").count
    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_epic_workflow_conflict)).to have_attributes(
        recommended_repair_action: "retry_job_after_epic_workflow_conflict",
        safe_to_auto_repair: true
      )
      expect(result.repair_executions).to include(repair_execution(:retry_job_after_epic_workflow_conflict, child))
    }.to change { child.workflows.where(trigger_kind: "chat_feedback").count }.by(1)

    expect(child.workflows.where(trigger_kind: "retry").count).to eq(retry_count)
    retry_workflow = child.reload.latest_workflow
    expect(retry_workflow.trigger_kind).to eq("chat_feedback")
    expect(retry_workflow.artifact("chat_feedback")).to eq("Please address the dock layout feedback.")
    expect(retry_workflow.artifact("retry_reason")).to eq("epic_workflow_conflict_recovered")
    expect(retry_workflow.artifact("cancelled_workflow_id")).to eq(cancelled.id)
    expect(retry_workflow.artifact("cancelled_trigger_kind")).to eq("chat_feedback")
    expect(retry_workflow.state).to be_in(%w[queued running])
    expect(retry_workflow.work_unit).to be_present
  end

  it "gracefully skips instead of raising when retrying a cancelled feedback workflow races an active WorkUnit" do
    # retry_cancelled_workflow's direct WorkUnits::Launcher call
    # (used for feedback-kind workflows) must be rescued too, same as the
    # RetryWorkflowEnqueuer/RunCheckpointResume paths it delegates to for
    # non-feedback kinds. The active_runtime_work_for_job? guard normally
    # prevents even reaching this call, so simulate it losing a TOCTOU
    # race by stubbing the instantiate call directly.
    epic = Factories.epic(user: job.user, repository: job.repository)
    epic.update!(state: "in_progress")
    parent = Factories.job_record(
      user: job.user,
      repository: job.repository,
      issue_number: 205,
      state: "implemented",
      epic: epic,
      branch_name: "syrus/direct-parent",
      pr_number: 905
    )
    parent.runs.create!(trigger_kind: "initial", agent_provider: parent.agent_provider, head_sha: "parent-head")
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 206, agent_provider: "claude")
    child.update!(epic: epic, parent_job: parent)
    child.dependencies.delete_all
    JobDependency.create!(job: child, depends_on_job: parent, source: "manual", satisfaction_mode: "success")
    child.latest_workflow.update_columns(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)
    child.latest_workflow.steps.update_all(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)
    child.latest_workflow.runs.update_all(state: "succeeded", started_at: 1.hour.ago, finished_at: 50.minutes.ago)

    cancelled = Workflows::ChatFeedback.instantiate(
      job: child,
      artifacts: {
        "chat_feedback" => "Please address the dock layout feedback.",
        "feedback_source" => { "chat_session_id" => 136 },
        "cancelled_reason" => EpicWorkflowLock::BLOCK_REASON,
        "cancelled_details" => {
          "keeper_workflow_id" => 123_456,
          "keeper_trigger_kind" => "stack_rebase"
        }
      }
    )
    first_step = cancelled.first_step
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_step.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")
    conflict = WorkUnits::Launcher::LockConflict.new(lock_key: "job:#{child.id}", work_unit: WorkUnit.new(id: -1))
    allow(WorkUnits::Launcher).to receive(:instantiate).and_call_original
    allow(WorkUnits::Launcher).to receive(:instantiate).with(hash_including(kind: "chat_feedback", job: child)).and_raise(conflict)

    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_epic_workflow_conflict)).to have_attributes(
        recommended_repair_action: "retry_job_after_epic_workflow_conflict"
      )
      expect(result.repair_executions).to include(repair_execution(:retry_job_after_epic_workflow_conflict, child, status: "skipped"))
    }.not_to change { child.workflows.where(trigger_kind: "chat_feedback").count }
  end

  it "retries a queued Job whose latest implementation workflow was cancelled without active replacement work" do
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 206, agent_provider: "claude")
    cancelled = child.latest_workflow
    first_step = cancelled.first_step
    first_run = first_step.runs.first

    cancelled.update!(artifacts: { "main_broken" => true })
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_step.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_run.update_columns(
      state: "cancelled",
      agent_outcome: "success",
      started_at: 30.minutes.ago,
      finished_at: 20.minutes.ago
    )
    child.update_columns(state: "queued")

    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_cancelled_workflow)).to have_attributes(
        recommended_repair_action: "retry_job_after_cancelled_workflow",
        safe_to_auto_repair: true
      )
      expect(plan(result, :retry_job_after_cancelled_workflow)).to have_attributes(
        target_type: "Job",
        target_id: child.id,
        auto_executable: true
      )
      expect(result.repair_executions).to include(repair_execution(:retry_job_after_cancelled_workflow, child))
    }.to change { child.workflows.where(trigger_kind: "retry").count }.by(1)

    retry_workflow = child.reload.latest_workflow
    expect(retry_workflow.trigger_kind).to eq("retry")
    expect(retry_workflow.artifact("retry_reason")).to eq("cancelled_workflow_recovered")
    expect(retry_workflow.artifact("cancelled_workflow_id")).to eq(cancelled.id)
    expect(retry_workflow.state).to be_in(%w[queued running])
  end

  it "does not create a retry workflow on every tick while a cancelled start block is still active" do
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 208, agent_provider: "claude")
    cancelled = child.latest_workflow
    first_step = cancelled.first_step
    first_run = first_step.runs.first

    child.repository.update!(risk_profile: "production")
    child.repository.update!(
      main_branch_health_enabled: true,
      main_branch_repair_blocks_work: true,
      ci_health: "broken",
      grader_health: "broken",
      landing_paused: true
    )
    cancelled.update!(
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
        "start_blocked_at" => 6.minutes.ago.iso8601,
        "start_blocked_last_seen_at" => 1.minute.ago.iso8601,
        "start_blocked_next_check_at" => 1.minute.ago.iso8601,
        "start_blocked_count" => 3
      }
    )
    cancelled.update_columns(state: "cancelled", started_at: 6.minutes.ago, finished_at: 1.minute.ago)
    first_step.update_columns(state: "cancelled", started_at: 6.minutes.ago, finished_at: 1.minute.ago)
    first_run.update_columns(state: "cancelled", started_at: 6.minutes.ago, finished_at: 1.minute.ago)
    child.update_columns(state: "queued")
    intent = cancelled.work_unit.work_intent

    workflow_count = child.workflows.count
    retry_count = child.workflows.where(trigger_kind: "retry").count

    results = 3.times.map do |index|
      reconcile_and_execute(work_intent_id: intent.id, now: Time.current + index.minutes)
    end

    expect(child.reload.workflows.count).to eq(workflow_count)
    expect(child.workflows.where(trigger_kind: "retry").count).to eq(retry_count)
    expect(kind(results.last, :requested_work_intent_without_active_unit)).to be_nil
    expect(plan(results.last, :launch_requested_work_intent)).to be_nil
    results.each do |result|
      expect(kind(result, :queued_job_after_cancelled_start_block)).to have_attributes(
        safe_to_auto_repair: false,
        recommended_repair_action: "wait_for_cancelled_start_block_to_clear"
      )
      expect(kind(result, :queued_job_after_cancelled_workflow)).to be_nil
      expect(plan(result, :wait_for_cancelled_start_block_to_clear)).to have_attributes(
        auto_executable: false,
        target_type: "Job",
        target_id: child.id
      )
      expect(plan(result, :retry_job_after_cancelled_workflow)).to be_nil
    end
  end

  it "relaunches cancelled stack-start-blocked intents once dependencies are ready regardless of recheck timing" do
    [ 5.minutes.from_now, 1.minute.ago ].each_with_index do |next_check_at, index|
      blocker = Factories.job_record(
        user: job.user,
        repository: job.repository,
        state: "closed",
        closure_reason: "pr_merged",
        issue_number: 300 + index
      )
      child = Factories.job(user: job.user, repository: job.repository, issue_number: 400 + index, agent_provider: "claude")
      JobDependency.create!(job: child, depends_on_job: blocker, source: "manual")
      cancelled = child.latest_workflow
      first_step = cancelled.first_step
      first_run = first_step.runs.first
      cancelled.update!(
        artifacts: {
          "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON,
          "start_blocked_at" => 10.minutes.ago.iso8601,
          "start_blocked_next_check_at" => next_check_at.iso8601
        }
      )
      cancelled.update_columns(state: "cancelled", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)
      first_step.update_columns(state: "cancelled", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)
      first_run.update_columns(state: "cancelled", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)
      cancelled.work_unit.mark_terminal!("cancelled")
      child.update_columns(state: "queued")
      intent = cancelled.work_unit.work_intent

      expect {
        result = reconcile_and_execute(work_intent_id: intent.id, now: Time.current)

        expect(kind(result, :queued_job_after_cancelled_start_block)).to be_nil
        expect(kind(result, :requested_work_intent_without_active_unit)).to have_attributes(
          recommended_repair_action: "launch_requested_work_intent",
          safe_to_auto_repair: true
        )
      }.to change { child.workflows.count }.by(1)
    end
  end

  it "does not retry a queued Job after cancelled workflow while active WorkUnit ownership exists" do
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 206, agent_provider: "claude")
    cancelled = child.latest_workflow
    cancelled.update!(artifacts: { "main_broken" => true })
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    cancelled.steps.update_all(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    cancelled.runs.update_all(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")
    active_work_unit_for(child, kind: "retry")

    result = reconcile(job_id: child.id)

    expect(kind(result, :queued_job_after_cancelled_workflow)).to be_nil
    expect(plan(result, :retry_job_after_cancelled_workflow)).to be_nil
  end

  it "does not retry a queued Job whose latest workflow cancellation was deliberate" do
    child = Factories.job(user: job.user, repository: job.repository, issue_number: 207, agent_provider: "claude")
    cancelled = child.latest_workflow
    first_step = cancelled.first_step
    first_run = first_step.runs.first

    cancelled.update!(artifacts: { "retry_cancelled_reason" => "pr_ready" })
    cancelled.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_step.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    first_run.update_columns(state: "cancelled", started_at: 30.minutes.ago, finished_at: 20.minutes.ago)
    child.update_columns(state: "queued")

    expect {
      result = reconcile_and_execute(job_id: child.id)

      expect(kind(result, :queued_job_after_cancelled_workflow)).to be_nil
      expect(plan(result, :retry_job_after_cancelled_workflow)).to be_nil
    }.not_to change { child.workflows.where(trigger_kind: "retry").count }
  end

  it "keeps the older Epic-wide workflow and cancels a later Epic-wide workflow" do
    epic = Factories.epic(user: job.user, repository: job.repository)
    first_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 203)
    second_job = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 204)
    first = Workflow.create!(job: first_job, trigger_kind: "stack_rebase")
    second = Workflow.create!(job: second_job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => 321 })
    first_step = Step.create!(workflow: first, kind: "stack_agent_rebase", position: 0)
    second_step = Step.create!(workflow: second, kind: "merge_train_build", position: 0)
    first_run = Run.create!(job: first_job, step: first_step, trigger_kind: "stack_rebase", agent_provider: "claude")
    second_run = Run.create!(job: second_job, step: second_step, trigger_kind: "merge_train", agent_provider: "claude")
    first.update_columns(state: "running", started_at: 2.minutes.ago, created_at: 2.minutes.ago)
    second.update_columns(state: "running", started_at: 1.minute.ago, created_at: 1.minute.ago)
    first_step.update_columns(state: "running", started_at: 2.minutes.ago)
    second_step.update_columns(state: "running", started_at: 1.minute.ago)
    first_run.update_columns(state: "running", started_at: 2.minutes.ago, last_heartbeat_at: Time.current)
    second_run.update_columns(state: "running", started_at: 1.minute.ago, last_heartbeat_at: Time.current)
    attach_work_unit(first, kind: "stack_rebase", state: "running")
    attach_work_unit(second, kind: "merge_train", state: "running")

    result = reconcile_and_execute

    expect(plan(result, :cancel_epic_workflow_conflict)).to have_attributes(target_id: second.id)
    expect(first.reload).to be_running
    expect(second.reload).to be_cancelled
  end

  it "cancels stale queued auto-retry workflows after a newer workflow succeeds" do
    source = workflow
    run.update_columns(state: "failed", agent_outcome: "worker_died", finished_at: 30.minutes.ago)
    step.update_columns(state: "failed", finished_at: 30.minutes.ago)
    source.update_columns(state: "failed", finished_at: 30.minutes.ago)

    successful = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "succeeded",
      created_at: 25.minutes.ago,
      started_at: 25.minutes.ago,
      finished_at: 20.minutes.ago
    )
    job.update!(state: "implemented")

    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: source,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: "retry_workflow",
      attempt_number: 2,
      scheduled_at: 10.minutes.ago,
      performed_at: 9.minutes.ago
    )
    stale = Workflows::Retry.instantiate(
      job: job,
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      agent_provider: "claude"
    )
    attach_work_unit(stale, state: "queued", kind: "retry")
    stale.update_columns(created_at: 9.minutes.ago)
    StepDispatcher.start_workflow(stale)
    stale.reload
    stale.first_step.runs.first.update_columns(created_at: 9.minutes.ago, updated_at: 9.minutes.ago)

    result = nil
    expect {
      result = reconcile_and_execute(job_id: job.id)
    }.to have_enqueued_job(WorkEngine::ReconcileJob).with(
      source: "WorkEngine::RepairExecutor::Policies::CancelStaleAutoRetryWorkflow",
      job_id: job.id,
      workflow_id: nil,
      run_id: nil
    )
    issue = kind(result, :stale_auto_retry_workflow)

    expect(issue).to be_present
    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(plan(result, :reenqueue_run)).to be_nil
    expect(plan(result, :cancel_stale_auto_retry_workflow)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: stale.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_stale_auto_retry_workflow, stale))
    expect(stale.reload).to be_cancelled
    expect(stale.first_step.runs.first.reload).to be_cancelled
    expect(attempt.reload).to have_attributes(skipped_reason_code: "source_workflow_superseded", skipped_reason: be_present)
  end

  it "keeps a queued repair retry when only an unrelated later workflow succeeded" do
    source = workflow
    run.update_columns(state: "failed", agent_outcome: "worker_died", finished_at: 30.minutes.ago)
    step.update_columns(state: "failed", finished_at: 30.minutes.ago)
    source.update_columns(state: "failed", trigger_kind: "ci_failure", finished_at: 30.minutes.ago)

    Workflow.create!(
      job: job,
      trigger_kind: "rebase",
      state: "succeeded",
      created_at: 25.minutes.ago,
      started_at: 25.minutes.ago,
      finished_at: 20.minutes.ago
    )
    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: source,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: "retry_workflow",
      attempt_number: 1,
      scheduled_at: 10.minutes.ago,
      performed_at: 9.minutes.ago
    )
    retry_workflow = Workflows::Retry.instantiate(
      job: job,
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      agent_provider: "claude"
    )
    attach_work_unit(retry_workflow, state: "queued", kind: "retry")
    retry_workflow.update_columns(created_at: 9.minutes.ago)

    result = reconcile(job_id: job.id)

    expect(kind(result, :stale_auto_retry_workflow)).to be_nil
    expect(plan(result, :cancel_stale_auto_retry_workflow)).to be_nil
    expect(retry_workflow.reload).to be_queued
    expect(attempt.reload.skipped_reason).to be_nil
  end

  it "cancels stale queued auto-retry workflows when the source workflow itself later succeeded" do
    source = workflow
    source.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    job.update!(state: "implemented")

    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: source,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died",
      retry_kind: "retry_workflow",
      attempt_number: 1,
      scheduled_at: 9.minutes.ago,
      performed_at: 8.minutes.ago
    )
    stale = Workflows::Retry.instantiate(
      job: job,
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      agent_provider: "claude"
    )
    attach_work_unit(stale, state: "queued", kind: "retry")
    stale.update_columns(created_at: 8.minutes.ago)
    StepDispatcher.start_workflow(stale)
    stale.reload
    stale.first_step.runs.first.update_columns(created_at: 8.minutes.ago, updated_at: 8.minutes.ago)

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :stale_auto_retry_workflow)).to be_present
    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(plan(result, :reenqueue_run)).to be_nil
    expect(plan(result, :cancel_stale_auto_retry_workflow)).to have_attributes(target_id: stale.id)
    expect(stale.reload).to be_cancelled
    expect(stale.first_step.runs.first.reload).to be_cancelled
    expect(attempt.reload).to have_attributes(skipped_reason_code: "source_workflow_superseded", skipped_reason: be_present)
  end

  # Cancelling the workflow and its WorkUnit is not the whole repair. A
  # requested WorkIntent is exactly what the launcher materializes the next
  # WorkUnit from, so leaving it behind rebuilds the same stale retry on the
  # next pass. Three intents produced fourteen cancelled workflows this way,
  # each leaving a workspace on disk.
  it "retires the WorkIntent behind a cancelled stale auto-retry" do
    source = workflow
    source.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 10.minutes.ago)
    job.update!(state: "implemented")
    attempt = AutoRetryAttempt.create!(
      job: job, workflow: source, run: run, agent_provider: "claude",
      failure_classification: "missing_required_tool_call", retry_kind: "resume_failed_step",
      attempt_number: 1, scheduled_at: 9.minutes.ago, performed_at: 8.minutes.ago
    )
    stale = Workflows::Retry.instantiate(
      job: job,
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      agent_provider: "claude"
    )
    unit = attach_work_unit(stale, state: "queued", kind: "retry")
    stale.update_columns(created_at: 8.minutes.ago)
    StepDispatcher.start_workflow(stale)
    stale.reload
    stale.first_step.runs.first.update_columns(created_at: 8.minutes.ago, updated_at: 8.minutes.ago)
    intent = unit.work_intent
    expect(intent.reload.state).to eq("requested")

    reconcile_and_execute(job_id: job.id)

    expect(stale.reload).to be_cancelled
    expect(intent.reload.state).to eq("cancelled")
    expect(intent.cancelled_at).to be_present
  end

  it "cancels stale queued auto-retry workflows after branch divergence recovery supersedes the source" do
    source = workflow
    job.update!(
      state: "implemented",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    source.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago)
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    source.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    source.set_artifact!("branch_divergence_recovery", {
      "action" => "superseded_by_current_pr_branch",
      "at" => 9.minutes.ago.iso8601
    })

    attempt = AutoRetryAttempt.create!(
      job: job,
      workflow: source,
      run: run,
      agent_provider: "claude",
      failure_classification: "branch_diverged",
      retry_kind: "retry_workflow",
      attempt_number: 1,
      scheduled_at: 8.minutes.ago,
      performed_at: 7.minutes.ago
    )
    stale = Workflows::Retry.instantiate(
      job: job,
      artifacts: { "auto_retry_attempt_id" => attempt.id },
      agent_provider: "claude"
    )
    attach_work_unit(stale, state: "queued", kind: "retry")
    stale.update_columns(created_at: 7.minutes.ago)
    StepDispatcher.start_workflow(stale)
    stale.reload
    stale.first_step.runs.first.update_columns(created_at: 7.minutes.ago, updated_at: 7.minutes.ago)

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :stale_auto_retry_workflow)).to be_present
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(plan(result, :reenqueue_run)).to be_nil
    expect(plan(result, :cancel_stale_auto_retry_workflow)).to have_attributes(target_id: stale.id)
    expect(stale.reload).to be_cancelled
    expect(stale.first_step.runs.first.reload).to be_cancelled
    expect(attempt.reload).to have_attributes(skipped_reason_code: "source_workflow_superseded", skipped_reason: be_present)
  end

  it "reconciles a queued Job with a cancelled latest retry once the PR is current, passing, and clean" do
    published = workflow
    published.update!(
      state: "succeeded",
      trigger_kind: "retry",
      started_at: 30.minutes.ago,
      finished_at: 25.minutes.ago,
      artifacts: { "publication_branch" => "syrus/direct-15" }
    )
    published_implementation = published.steps.create!(kind: "implement", position: 1, state: "succeeded")
    published_implementation.runs.create!(job: job, trigger_kind: "retry", state: "succeeded", head_sha: "ready-head")
    step.update_columns(state: "succeeded", started_at: 30.minutes.ago, finished_at: 25.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 30.minutes.ago, finished_at: 25.minutes.ago)
    failed = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "failed",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )
    failed_step = failed.steps.create!(kind: "pr_open", position: 0, state: "failed")
    failed_step.runs.create!(job: job, trigger_kind: "retry", agent_provider: "claude", state: "failed", finished_at: 15.minutes.ago)
    cancelled = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "cancelled",
      started_at: 5.minutes.ago,
      finished_at: 1.minute.ago,
      artifacts: { "retry_cancelled_reason" => "stale_auto_retry" }
    )
    cancelled.steps.create!(kind: "prepare", position: 0, state: "cancelled")
    job.update!(
      state: "queued",
      pr_number: 2174,
      branch_name: "syrus/direct-15",
      pr_checks_state: "passing",
      mergeability_head_sha: "ready-head",
      commits_behind_base: 0,
      github_mergeable_state: "clean"
    )

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :unambiguous_job_state_drift)).to have_attributes(
      recommended_repair_action: "reconcile_job_state",
      safe_to_auto_repair: true
    )
    expect(plan(result, :reconcile_job_state)).to have_attributes(target_id: job.id)
    expect(job.reload).to be_implemented
    expect(job.latest_workflow).to eq(cancelled)
  end

  it "reconciles a queued Job whose cancelled workflow already opened a clean PR" do
    workflow.update!(
      state: "cancelled",
      trigger_kind: "initial",
      started_at: 30.minutes.ago,
      finished_at: 1.minute.ago,
      artifacts: { "publication_branch" => "syrus/direct-84" }
    )
    step.update_columns(kind: "pr_open", state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    run.update_columns(state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    job.update!(
      state: "queued",
      pr_number: 5,
      branch_name: "syrus/direct-84",
      pr_checks_state: nil,
      commits_behind_base: 0,
      github_mergeable_state: "clean"
    )

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :unambiguous_job_state_drift)).to have_attributes(
      recommended_repair_action: "reconcile_job_state",
      safe_to_auto_repair: true
    )
    expect(plan(result, :reconcile_job_state)).to have_attributes(target_id: job.id)
    expect(plan(result, :retry_job_after_cancelled_workflow)).to be_nil
    expect(job.reload.state).to eq("implemented")
  end

  it "fails an implemented Job whose PR-producing workflow never published a tracked PR" do
    orphaned = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
    orphaned_workflow = Workflow.create!(
      job: orphaned,
      trigger_kind: "initial",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    orphaned_workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    orphaned_workflow.steps.create!(kind: "pr_open", position: 1, state: "cancelled")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :implemented_job_missing_pr)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_implemented_job_missing_pr"
    )
    expect(plan(result, :fail_implemented_job_missing_pr)).to have_attributes(target_id: orphaned.id)
    expect(result.repair_executions).to include(repair_execution(:fail_implemented_job_missing_pr, orphaned))
    expect(orphaned.reload).to be_failed
  end

  it "does not fail an implemented Job missing a PR while active WorkUnit ownership exists" do
    orphaned = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
    orphaned_workflow = Workflow.create!(
      job: orphaned,
      trigger_kind: "initial",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    orphaned_workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    orphaned_workflow.steps.create!(kind: "pr_open", position: 1, state: "cancelled")
    active_work_unit_for(orphaned, kind: "retry")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :implemented_job_missing_pr)).to be_nil
    expect(plan(result, :fail_implemented_job_missing_pr)).to be_nil
    expect(orphaned.reload).to be_implemented
  end

  it "does not fail an implemented Job whose latest workflow has no review-publication policy" do
    orphaned = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
    manual_workflow = Workflow.create!(
      job: orphaned,
      trigger_kind: "manual",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    manual_workflow.steps.create!(kind: "manual", position: 0, state: "succeeded")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :implemented_job_missing_pr)).to be_nil
    expect(plan(result, :fail_implemented_job_missing_pr)).to be_nil
    expect(orphaned.reload).to be_implemented
  end

  it "does not promote a failed Job back to implemented when the succeeded Workflow never published a PR" do
    orphaned = Factories.job_record(user: job.user, repository: job.repository, state: "failed")
    orphaned_workflow = Workflow.create!(
      job: orphaned,
      trigger_kind: "initial",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    orphaned_workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    orphaned_workflow.steps.create!(kind: "pr_open", position: 1, state: "cancelled")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :unambiguous_job_state_drift)).to be_nil
    expect(plan(result, :reconcile_job_state)).to be_nil
    expect(orphaned.reload).to be_failed
  end

  it "fails a running Job whose succeeded Workflow never published a PR" do
    orphaned = Factories.job_record(user: job.user, repository: job.repository, state: "running")
    orphaned_workflow = Workflow.create!(
      job: orphaned,
      trigger_kind: "initial",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    orphaned_workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    orphaned_workflow.steps.create!(kind: "pr_open", position: 1, state: "cancelled")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :unambiguous_job_state_drift)).to have_attributes(
      recommended_repair_action: "reconcile_job_state"
    )
    expect(plan(result, :reconcile_job_state)).to have_attributes(target_id: orphaned.id)
    expect(orphaned.reload).to be_failed
  end

  it "fails an approved Job with no tracked PR so it cannot block the landing queue" do
    orphaned = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "approved",
      approved_at: 1.minute.ago,
      approved_via: "operator"
    )

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :approved_job_missing_pr)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_approved_job_missing_pr"
    )
    expect(plan(result, :fail_approved_job_missing_pr)).to have_attributes(target_id: orphaned.id)
    expect(result.repair_executions).to include(repair_execution(:fail_approved_job_missing_pr, orphaned))
    expect(orphaned.reload).to be_failed
  end

  it "does not fail an approved Job missing a PR while active WorkUnit ownership exists" do
    orphaned = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "approved",
      approved_at: 1.minute.ago,
      approved_via: "operator"
    )
    active_work_unit_for(orphaned, kind: "manual")

    result = reconcile_and_execute(job_id: orphaned.id)

    expect(kind(result, :approved_job_missing_pr)).to be_nil
    expect(plan(result, :fail_approved_job_missing_pr)).to be_nil
    expect(orphaned.reload).to be_approved
  end

  it "does not fail an implemented fork-review Job with a staging PR" do
    fork_review = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "implemented",
      fork_review_pr_number: 17
    )
    fork_workflow = Workflow.create!(
      job: fork_review,
      trigger_kind: "initial",
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    fork_workflow.steps.create!(kind: "prepare", position: 0, state: "succeeded")
    fork_workflow.steps.create!(kind: "pr_open", position: 1, state: "succeeded")

    result = reconcile_and_execute(job_id: fork_review.id)

    expect(kind(result, :implemented_job_missing_pr)).to be_nil
    expect(plan(result, :fail_implemented_job_missing_pr)).to be_nil
    expect(fork_review.reload).to be_implemented
  end

  it "does not fail an approved fork-review Job with a staging PR" do
    fork_review = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "approved",
      approved_at: 1.minute.ago,
      approved_via: "operator",
      fork_review_pr_number: 17
    )

    result = reconcile_and_execute(job_id: fork_review.id)

    expect(kind(result, :approved_job_missing_pr)).to be_nil
    expect(plan(result, :fail_approved_job_missing_pr)).to be_nil
    expect(fork_review.reload).to be_approved
  end

  it "reconciles a queued Job whose latest Workflow is already running" do
    workflow.update!(state: "running", started_at: 5.minutes.ago)
    step.update_columns(state: "running", started_at: 5.minutes.ago)
    run.update_columns(state: "running", started_at: 5.minutes.ago, last_heartbeat_at: Time.current)
    job.update!(state: "queued")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :unambiguous_job_state_drift)).to have_attributes(
      recommended_repair_action: "reconcile_job_state",
      safe_to_auto_repair: true
    )
    expect(plan(result, :reconcile_job_state)).to have_attributes(target_id: job.id)
    expect(job.reload).to be_running
  end

  it "discards stale branch-diverged workflow output when the current PR head matches the protected remote SHA" do
    job.update!(
      state: "queued",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    workflow.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago)
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    newer = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "cancelled",
      created_at: 1.minute.ago,
      finished_at: 1.minute.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :stale_branch_diverged_workflow)).to have_attributes(
      severity: "info",
      safe_to_auto_repair: true,
      recommended_repair_action: "discard_superseded_branch_output"
    )
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(plan(result, :discard_superseded_branch_output)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(result.repair_executions).to include(repair_execution(:discard_superseded_branch_output, workflow))
    expect(workflow.reload.artifact("branch_divergence_recovery")).to include(
      "action" => "superseded_by_current_pr_branch"
    )
    expect(job.reload).to be_queued
    expect(newer.reload).to be_cancelled
  end

  # AutoRetryJob skips an attempt whose source Run's workspace the PR branch
  # has moved past ("job branch was rewritten"), a budget-exempt reason that
  # also requests a reconciliation. The planner did not check the same thing,
  # so every pass scheduled another attempt from the same Run, without end
  # (Agreement.rewritten_before_loops).
  it "does not keep scheduling retries from a Run whose branch was rewritten" do
    job.update!(state: "failed", pr_number: 77, branch_name: "syrus/issue-42-#{job.id}")
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    step.update_columns(state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago, agent_provider: "claude", head_sha: "a" * 40)
    run.create_run_failure_classification!(classification: "timeout", retryable: true, confidence: 0.9, reason: "timed out", classified_at: 10.minutes.ago)
    job.update_columns(mergeability_head_sha: "b" * 40, mergeability_checked_at: 1.minute.ago)

    3.times do
      reconcile_and_execute(workflow_id: workflow.id)
      AutoRetryAttempt.pending.each { |attempt| AutoRetryJob.perform_now(attempt.id) }
    end

    expect(AutoRetryAttempt.where(run: run).count).to be <= 1
  end

  # The divergence recovery retries from the current PR branch, so the branch
  # having moved is its premise. AutoRetryJob's rewritten-branch skip applied
  # to it as well, so the recovery was skipped and replanned on every pass and
  # never ran.
  it "performs the branch-divergence recovery retry instead of skipping it as rewritten" do
    job.update!(state: "failed", pr_number: 77, branch_name: "syrus/issue-42-#{job.id}", mergeability_head_sha: "remote-head")
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago, agent_provider: "claude", head_sha: "stale-local")
    run.create_run_failure_classification!(classification: "branch_diverged", retryable: false, confidence: 0.95, reason: "diverged", classified_at: 10.minutes.ago)
    workflow.set_artifact!("branch_divergence", { "branch" => job.branch_name, "remote_sha" => "remote-head", "local_sha" => "stale-local" })
    job.update_columns(mergeability_checked_at: 1.minute.ago)

    reconcile_and_execute(workflow_id: workflow.id)
    attempt = AutoRetryAttempt.find_by!(run: run, retry_kind: "retry_workflow")
    attempt.update_columns(scheduled_at: 1.minute.ago)
    AutoRetryJob.perform_now(attempt.id)

    expect(attempt.reload.skipped_reason_code).not_to eq("branch_rewritten")
  end

  it "plans a fresh retry from the current PR branch for the latest failed branch divergence" do
    job.update!(
      state: "failed",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago, agent_provider: "claude")
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :branch_diverged_pr_open)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "retry_workflow"
    )
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(plan(result, :retry_workflow)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(AutoRetryAttempt.where(job: job, workflow: workflow, run: run, retry_kind: "retry_workflow")).to exist
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(AutoRetryJob)
  end

  it "does not plan a competing retry across repeated reconciler passes while branch-divergence recovery is already queued" do
    job.update!(
      state: "failed",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    workflow.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago, agent_provider: "claude")
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    workflow.set_artifact!("branch_divergence_recovery_pending", {
      "action" => "force_push",
      "at" => 1.minute.ago.iso8601
    })

    first_pass = reconcile_and_execute(workflow_id: workflow.id)
    second_pass = reconcile_and_execute(workflow_id: workflow.id)

    [ first_pass, second_pass ].each do |result|
      expect(kind(result, :branch_diverged_pr_open)).to be_nil
      expect(plan(result, :retry_workflow)).to be_nil
    end
    expect(AutoRetryAttempt.where(job: job, workflow: workflow, retry_kind: "retry_workflow")).not_to exist
  end

  it "does not plan a fresh retry while active WorkUnit ownership exists for the Job" do
    job.update!(
      state: "failed",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    workflow.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago, agent_provider: "claude")
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    active_work_unit_for(job, kind: "retry")

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :branch_diverged_pr_open)).to be_nil
    expect(plan(result, :retry_workflow)).to be_nil
    expect(AutoRetryAttempt.where(job: job, workflow: workflow, run: run, retry_kind: "retry_workflow")).not_to exist
  end

  it "marks a failed Job implemented after the latest branch-diverged workflow was superseded by the current PR branch" do
    job.update_columns(
      state: "failed",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "remote-head"
    )
    workflow.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago)
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    workflow.set_artifact!("branch_divergence_recovery", {
      "action" => "superseded_by_current_pr_branch",
      "at" => 9.minutes.ago.iso8601
    })

    result = reconcile_and_execute(job_id: job.id)

    issue = kind(result, :unambiguous_job_state_drift)
    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "reconcile_job_state"
    )
    expect(issue.evidence).to include(
      "target_state" => "implemented",
      "reason" => "latest workflow :failed but recovered branch divergence shows Job has a ready PR"
    )
    expect(plan(result, :reconcile_job_state)).to have_attributes(auto_executable: true)
    expect(job.reload).to be_implemented
  end

  it "does not mark a failed recovered branch-divergence Job implemented when the current PR head no longer matches" do
    job.update_columns(
      state: "failed",
      pr_number: 77,
      branch_name: "syrus/issue-42-#{job.id}",
      mergeability_head_sha: "newer-remote-head"
    )
    workflow.update_columns(state: "failed", trigger_kind: "retry", finished_at: 10.minutes.ago)
    step.update_columns(kind: "pr_open", state: "failed", finished_at: 10.minutes.ago)
    run.update_columns(state: "failed", finished_at: 10.minutes.ago)
    run.create_run_failure_classification!(
      classification: "branch_diverged",
      retryable: false,
      confidence: 0.95,
      reason: "The PR branch changed before Syrus could push this workflow.",
      classified_at: 10.minutes.ago
    )
    workflow.set_artifact!("branch_divergence", {
      "branch" => job.branch_name,
      "remote_sha" => "remote-head",
      "local_sha" => "stale-local"
    })
    workflow.set_artifact!("branch_divergence_recovery", {
      "action" => "superseded_by_current_pr_branch",
      "at" => 9.minutes.ago.iso8601
    })

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :unambiguous_job_state_drift)).to be_nil
    expect(job.reload).to be_failed
  end

  it "does not re-enqueue a queued Run while a normal-queue RunJob is scheduled for retry" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_storage_key: "storage-dead")
    solid_queue_run_job(run, ready: true, queue_name: "resume-storage-dead", created_at: 5.minutes.ago)
    scheduled = solid_queue_run_job(run, run_at: 15.seconds.from_now, queue_name: "runs", created_at: Time.current)

    result = reconcile(run_id: run.id)

    expect(kind(result, :queued_run_on_dead_resume_queue)).to be_nil
    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(result.snapshot.solid_queue_jobs.find { |job| job[:id] == scheduled.id }).to include(
      scheduled: true,
      scheduled_at: be_within(1.second).of(scheduled.scheduled_execution.scheduled_at)
    )
    expect(result.repair_plans.select { |repair_plan| repair_plan.action == "reenqueue_run" }).to be_empty
  end

  it "executes safe queued Run re-enqueue repairs when requested" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.to have_enqueued_job(RunJob).with(run.id)

    expect(result.repair_executions.map(&:status)).to include("applied")
    expect(JobLog.where(run: run).pluck(:chunk)).to include(
      match(/\[work-engine reconciler\] applying reenqueue_run/),
      match(/\[work-engine reconciler\] applied reenqueue_run/)
    )
  end

  it "repairs exhausted pinned host admission deferrals by deleting queue rows before clearing affinity and re-enqueueing" do
    ensure_solid_queue_test_tables!
    run.update_columns(state: "queued", created_at: 20.minutes.ago, updated_at: 20.minutes.ago, started_at: nil)
    update_columns_with_artifacts(workflow, state: "running",
      started_at: 20.minutes.ago,
      worker_hostname: "worker-critical",
      worker_storage_key: "storage-critical",
      artifacts: {
        "run_host_admission" => {
          "reason" => "local_worker_pressure_critical",
          "run_id" => run.id,
          "deferral_count" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "deferral_budget" => RunJob::PINNED_HOST_ADMISSION_DEFERRAL_BUDGET,
          "hostname" => "worker-critical"
        }
      }
    )
    stale_job = solid_queue_run_job(run, ready: true, queue_name: "resume-storage-critical", created_at: 20.minutes.ago)

    expect {
      reconcile_and_execute(run_id: run.id)
    }.to have_enqueued_job(RunJob).with(run.id).on_queue("runs")

    expect(SolidQueue::Job.where(id: stale_job.id)).to be_empty
    expect(workflow.reload.worker_hostname).to be_nil
    expect(workflow.worker_storage_key).to be_nil
  end

  it "classifies a queued Run with a stale SolidQueue claim" do
    solid_queue_run_job(run, claimed: true, created_at: 15.minutes.ago)
    run.update_columns(state: "queued", created_at: 15.minutes.ago, updated_at: 15.minutes.ago)

    result = reconcile(run_id: run.id)
    issue = kind(result, :queued_run_stale_queue_claim)

    expect(issue.severity).to eq("warning")
    expect(issue.safe_to_auto_repair).to eq(false)
    expect(issue.recommended_repair_action).to eq("check_queue_worker_or_wait")
    expect(plan(result, :diagnose_queue_starvation).auto_executable).to eq(false)
  end

  it "classifies a stale running Run without live worker evidence" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    step.update_columns(kind: "implement", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue.severity).to eq("critical")
    expect(issue.safe_to_auto_repair).to eq(true)
    expect(issue.recommended_repair_action).to eq("fail_run_as_worker_died")
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to have_attributes(
      auto_executable: true,
      target_id: run.id
    )
    expect(run.reload.state).to eq("running")
  end

  def expect_authorization_checkpoint_to_prevent_reaping(origin:, deduplication_key:, checkpoint_state: "waiting")
    started_at = (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    run.update_columns(state: "running", started_at: started_at, last_heartbeat_at: started_at)
    step.update_columns(kind: "implement", state: "running", started_at: started_at)
    workflow.update_columns(state: "running", started_at: started_at)
    job.update_columns(state: "running", started_at: started_at)
    request = ChatPendingAction.create!(
      request_kind: "authorization_request", user: job.user, repository: job.repository,
      origin: origin, subject: job.user, runtime_role: "implementer",
      deduplication_key: deduplication_key,
      purpose: "Request a protected operation"
    )
    request.checkpoint_authorization!(payload: { run_id: run.id })
    request.begin_authorization_resume! if checkpoint_state.in?(%w[resuming resume_failed])
    request.fail_authorization_resume!(RuntimeError.new("queue unavailable")) if checkpoint_state == "resume_failed"

    result = reconcile(run_id: run.id)

    expect(kind(result, :running_run_without_live_worker_evidence)).to be_nil
    expect(result.repair_plans.map(&:action)).not_to include("mark_worker_died_and_retry_failed_step")
    expect(run.reload).to be_running
    expect(job.reload).to be_running
  end

  it "does not reap a running Run suspended at a Run authorization checkpoint" do
    expect_authorization_checkpoint_to_prevent_reaping(
      origin: run,
      deduplication_key: "reconciler-run-authorization-checkpoint"
    )
  end

  %w[resuming resume_failed].each do |checkpoint_state|
    it "does not reap a running Run while its authorization checkpoint is #{checkpoint_state}" do
      expect_authorization_checkpoint_to_prevent_reaping(
        origin: run,
        deduplication_key: "reconciler-run-authorization-checkpoint-#{checkpoint_state}",
        checkpoint_state:
      )
    end
  end

  it "does not reap a running Run suspended at a Workflow authorization checkpoint" do
    expect_authorization_checkpoint_to_prevent_reaping(
      origin: workflow,
      deduplication_key: "reconciler-workflow-authorization-checkpoint"
    )
  end

  it "does not reap a running Run suspended at a Job authorization checkpoint" do
    expect_authorization_checkpoint_to_prevent_reaping(
      origin: job,
      deduplication_key: "reconciler-job-authorization-checkpoint"
    )
  end

  it "does not fail a stale-heartbeat grader while its SolidQueue worker still owns the execution" do
    ensure_solid_queue_test_tables!
    started_at = (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    process = SolidQueue::Process.create!(
      hostname: "worker-live",
      kind: "worker",
      last_heartbeat_at: Time.current,
      metadata: {},
      name: "worker-live:1",
      pid: 123,
      created_at: started_at
    )
    solid_queue_run_job(run, claimed: true, process_id: process.id, created_at: started_at)
    run.update_columns(state: "running", started_at: started_at, last_heartbeat_at: started_at)
    step.update_columns(kind: "grader", state: "running", started_at: started_at)
    workflow.update_columns(state: "running", started_at: started_at)

    result = reconcile(run_id: run.id)

    expect(kind(result, :running_run_without_live_worker_evidence)).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(result.repair_plans.map(&:action)).not_to include("mark_worker_died")
    expect(run.reload).to be_running
  end

  it "auto-repairs a detached running Run after the short worker-evidence grace" do
    ensure_solid_queue_test_tables!
    heartbeat_at = 4.minutes.ago
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: heartbeat_at
    )
    step.update_columns(kind: "implement", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died",
      check_after: nil
    )
    expect(issue.evidence).to include(
      "detached_worker_evidence" => true,
      "detached_worker_evidence_grace_seconds" => 180
    )
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to have_attributes(
      auto_executable: true,
      target_id: run.id
    )
  end

  it "does not repair a detached Run whose heartbeat is still fresh" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 30.seconds.ago
    )
    step.update_columns(kind: "prepare", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(result.repair_plans.map(&:action)).not_to include("mark_worker_died_and_retry_failed_step")
    expect(run.reload).to be_running
  end

  it "does not treat a live sibling Run queue execution as evidence for a detached Run" do
    ensure_solid_queue_test_tables!
    heartbeat_at = 4.minutes.ago
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: heartbeat_at)
    step.update_columns(kind: "implement", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)

    sibling_step = workflow.steps.create!(kind: "grader", position: 1, state: "running", started_at: 1.minute.ago)
    sibling_run = Run.create!(
      job: job,
      step: sibling_step,
      trigger_kind: "initial",
      state: "running",
      started_at: 1.minute.ago,
      last_heartbeat_at: 1.minute.ago
    )
    solid_queue_run_job(sibling_run, claimed: true, created_at: 1.minute.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)

    expect(kind(result, :running_run_without_live_worker_evidence)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died"
    )
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to have_attributes(
      auto_executable: true,
      target_id: run.id
    )
  end

  it "auto-repairs a fresh running Run when its latest spawned process is known orphaned" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 30.seconds.ago
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    spawned_process = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 9.minutes.ago,
      last_chunk_at: 8.minutes.ago,
      finished_at: 7.minutes.ago,
      outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died",
      check_after: nil
    )
    expect(issue.affected_ids.fetch(:spawned_process_ids)).to include(spawned_process.id)
    expect(issue.evidence).to include(
      "terminal_spawned_process" => spawned_process.id,
      "terminal_spawned_process_outcome" => "orphaned",
      "terminal_orphan_process_ready" => true
    )
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to have_attributes(
      auto_executable: true,
      target_id: run.id
    )
    expect(run.reload).to be_running
  end

  it "does not treat a stale unfinished grader process as live worker evidence" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: 40.minutes.ago,
      last_heartbeat_at: 35.minutes.ago
    )
    step.update_columns(kind: "grader", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    stale_process = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "grader",
      command: "bin/test-slow",
      hostname: "worker-1",
      started_at: 40.minutes.ago,
      last_chunk_at: 20.minutes.ago
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died",
      check_after: nil
    )
    expect(issue.evidence).to include(
      "live_spawned_process" => nil,
      "last_heartbeat_age_seconds" => be >= Run::STALE_HEARTBEAT_THRESHOLD.to_i
    )
    expect(issue.affected_ids.fetch(:spawned_process_ids)).to include(stale_process.id)
  end

  it "waits for the orphan grace period before repairing a just-orphaned running Run" do
    ensure_solid_queue_test_tables!
    finished_at = 30.seconds.ago
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 30.seconds.ago
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    spawned_process = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 2.minutes.ago,
      last_chunk_at: 90.seconds.ago,
      finished_at: finished_at,
      outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(issue.check_after).to be_within(1.second).of(finished_at + described_class::ORPHAN_RUN_GRACE_PERIOD)
    expect(issue.evidence).to include(
      "terminal_spawned_process" => spawned_process.id,
      "terminal_spawned_process_outcome" => "orphaned",
      "terminal_orphan_process_ready" => false
    )
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to be_nil
    expect(plan(result, :capture_run_diagnostics)).to have_attributes(auto_executable: false, target_id: run.id)
  end

  it "surfaces an operator-visible warning when an orphaned running Run repair declines to add work" do
    ensure_solid_queue_test_tables!
    step.update_columns(kind: "implement")
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 30.seconds.ago
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 9.minutes.ago,
      last_chunk_at: 8.minutes.ago,
      finished_at: 7.minutes.ago,
      outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
    decision = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: 10.minutes.from_now,
      failure_count: 5,
      job_count: 3,
      signature: "worker_died"
    )
    allow(ProviderCircuitBreaker).to receive(:call).and_call_original
    allow(ProviderCircuitBreaker).to receive(:call).with("claude", any_args).and_return(decision)
    allow(ProviderCircuitBreaker).to receive(:open_circuits).and_return([ decision ])

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.not_to change { AutoRetryAttempt.count }

    issue = kind(result, :running_run_without_live_worker_evidence)
    execution = result.repair_executions.find { |entry| entry.action == "mark_worker_died_and_retry_failed_step" }
    Observability::EventSink.flush!(kinds: [ :work_engine_reconciler_activity ])
    event = WorkEngineReconcilerActivityEvent.find_by!(
      event_type: "repair_executed",
      issue_kind: "running_run_without_live_worker_evidence",
      repair_action: "mark_worker_died_and_retry_failed_step",
      repair_status: "skipped"
    )

    expect(issue.safe_to_auto_repair).to eq(true)
    # The repair still skips and still records a warn-severity event, which is
    # what this example is for. The reason has changed: an agentic Step gets
    # in-place replacement work from worker-death propagation, so follow-up
    # work already exists and the repair declines to add more rather than
    # reporting the open circuit. The circuit stubs stay to show that
    # existing replacement work takes precedence over the circuit check.
    expect(execution.status).to eq("skipped")
    expect(job.runs.active.where.not(id: run.id)).to exist
    expect(event).to have_attributes(
      severity: "warn",
      run_id: run.id
    )
  end

  it "finds terminal spawned-process evidence without expression-ordering the audit table" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 30.seconds.ago
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    older = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 9.minutes.ago,
      finished_at: 8.minutes.ago,
      outcome: "failed"
    )
    newer = SpawnedProcess.create!(
      run: run,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 7.minutes.ago,
      finished_at: 6.minutes.ago,
      outcome: "orphaned"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      next if payload[:name] == "SCHEMA" || payload[:cached]

      sql = payload[:sql].to_s
      queries << sql if sql.include?("spawned_processes")
    end
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { reconcile(run_id: run.id) }
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue.evidence).to include(
      "terminal_spawned_process" => newer.id,
      "terminal_spawned_process_outcome" => "orphaned",
      "terminal_orphan_process_ready" => true
    )
    expect(issue.affected_ids.fetch(:spawned_process_ids)).to include(newer.id, older.id)
    expect(queries.join("\n")).not_to include("COALESCE")
  end

  it "reports an accurate check_after for detached running Runs inside the short worker-evidence grace" do
    ensure_solid_queue_test_tables!
    heartbeat_at = 2.minutes.ago
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: heartbeat_at
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(issue.check_after).to be_within(1.second).of(heartbeat_at + described_class::DETACHED_WORKER_EVIDENCE_GRACE)
    expect(issue.evidence).to include("detached_worker_evidence" => true)
    expect(plan(result, :capture_run_diagnostics)).to have_attributes(auto_executable: false, target_id: run.id)
  end

  it "keeps active SolidQueue running Runs on the stale-heartbeat deadline" do
    ensure_solid_queue_test_tables!
    heartbeat_at = 4.minutes.ago
    solid_queue_run_job(run, claimed: true, created_at: 30.seconds.ago)
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: heartbeat_at
    )
    step.update_columns(kind: "implement", state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(issue.check_after).to be_within(1.second).of(heartbeat_at + Run::STALE_HEARTBEAT_THRESHOLD)
    expect(issue.evidence).to include("detached_worker_evidence" => false)
  end

  it "does not auto-repair a non-agentic Run while a live worker still owns its queue claim" do
    ensure_solid_queue_test_tables!
    heartbeat_at = 4.minutes.ago
    solid_queue_run_job(run, claimed: true, created_at: 30.seconds.ago)
    step.update_columns(kind: "grader", state: "running", started_at: 10.minutes.ago)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    run.update_columns(
      state: "running",
      started_at: 10.minutes.ago,
      last_heartbeat_at: heartbeat_at
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: false,
      recommended_repair_action: "capture_diagnostics"
    )
    expect(issue.evidence).to include(
      "detached_worker_evidence" => false,
      "non_agentic_without_live_process" => true,
      "non_agentic_no_process_grace_seconds" => 180,
      "solid_queue_execution_live" => true
    )
    expect(plan(result, :mark_worker_died_and_retry_failed_step)).to be_nil
  end

  # A live claim proves the worker process is alive, not the thread running
  # this Run: a grader thread hung for hours after its last command while its
  # worker kept the claim, so nothing ever repaired it.
  it "repairs a Run wedged inside a live worker once it has gone an hour without activity" do
    ensure_solid_queue_test_tables!
    heartbeat_at = (described_class::WEDGED_RUNNING_RUN_AFTER + 5.minutes).ago
    live_worker = SolidQueue::Process.create!(
      hostname: "worker-1", kind: "worker", last_heartbeat_at: 10.seconds.ago, metadata: {},
      name: "worker-1:1", pid: 123, created_at: heartbeat_at - 2.minutes
    )
    solid_queue_run_job(run, claimed: true, process_id: live_worker.id, created_at: heartbeat_at - 2.minutes)
    step.update_columns(kind: "grader", state: "running", started_at: heartbeat_at - 2.minutes)
    workflow.update_columns(state: "running", started_at: heartbeat_at - 2.minutes)
    run.update_columns(state: "running", created_at: heartbeat_at - 3.minutes, started_at: heartbeat_at - 2.minutes, last_heartbeat_at: heartbeat_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died"
    )
    expect(issue.evidence).to include("solid_queue_execution_live" => true, "wedged_in_live_worker" => true)
  end

  it "keeps a quiet Run inside a live worker while it is short of the wedged threshold" do
    ensure_solid_queue_test_tables!
    heartbeat_at = (described_class::WEDGED_RUNNING_RUN_AFTER - 5.minutes).ago
    live_worker = SolidQueue::Process.create!(
      hostname: "worker-1", kind: "worker", last_heartbeat_at: 10.seconds.ago, metadata: {},
      name: "worker-1:1", pid: 123, created_at: heartbeat_at - 2.minutes
    )
    solid_queue_run_job(run, claimed: true, process_id: live_worker.id, created_at: heartbeat_at - 2.minutes)
    step.update_columns(kind: "grader", state: "running", started_at: heartbeat_at - 2.minutes)
    workflow.update_columns(state: "running", started_at: heartbeat_at - 2.minutes)
    run.update_columns(state: "running", created_at: heartbeat_at - 3.minutes, started_at: heartbeat_at - 2.minutes, last_heartbeat_at: heartbeat_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    issue = kind(reconcile(run_id: run.id), :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(safe_to_auto_repair: false, recommended_repair_action: "capture_diagnostics")
    expect(issue.evidence).to include("wedged_in_live_worker" => false)
  end

  it "cancels a stale running Run left behind under an already-cancelled Workflow" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    step.update_columns(state: "cancelled", started_at: run.started_at, finished_at: run.started_at)
    workflow.update_columns(state: "cancelled", started_at: run.started_at, finished_at: run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    # Default (no explicit run_id/workflow_id) scan scope — the same path every
    # automatic reconciler entry point (ReapStaleRunsJob, LandingQueueProcessor,
    # etc.) uses. Before the fix, scoped_workflows dropped this cancelled
    # Workflow entirely, so the stale Run was never visible here.
    result = reconcile(job_id: job.id)
    issue = kind(result, :cleanup_blocked_by_active_descendants)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_terminal_workflow_active_descendants"
    )
    expect(issue.affected_ids[:run_ids]).to eq([ run.id ])

    executed = reconcile_and_execute(job_id: job.id)
    repair_plan = plan(executed, :cancel_terminal_workflow_active_descendants)

    expect(repair_plan).to have_attributes(auto_executable: true, target_id: workflow.id)
    expect(run.reload).to have_attributes(state: "cancelled", agent_outcome: nil)
  end

  it "cancels a stale running Run left behind under an already-succeeded Workflow" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    step.update_columns(state: "succeeded", started_at: run.started_at, finished_at: run.started_at)
    workflow.update_columns(state: "succeeded", started_at: run.started_at, finished_at: run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(job_id: job.id)
    issue = kind(result, :cleanup_blocked_by_active_descendants)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_terminal_workflow_active_descendants"
    )
    expect(issue.affected_ids[:run_ids]).to eq([ run.id ])

    executed = reconcile_and_execute(job_id: job.id)
    repair_plan = plan(executed, :cancel_terminal_workflow_active_descendants)

    expect(repair_plan).to have_attributes(auto_executable: true, target_id: workflow.id)
    expect(run.reload).to have_attributes(state: "cancelled", agent_outcome: nil)
  end

  it "records why active descendant Steps were cancelled under a terminal Workflow" do
    failed_step = Step.create!(workflow: workflow, kind: "grader_collect", position: 2)
    queued_tail = Step.create!(workflow: workflow, kind: "summarize", position: 3)
    step.update!(next_step: failed_step)
    failed_step.update!(next_step: queued_tail)
    step.update_columns(state: "succeeded", started_at: 10.minutes.ago, finished_at: 9.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 10.minutes.ago, finished_at: 9.minutes.ago)
    failed_step.update_columns(state: "failed", started_at: 8.minutes.ago, finished_at: 7.minutes.ago)
    queued_tail.update_columns(state: "queued", started_at: nil, finished_at: nil)
    # A cancelled Workflow: a failed one keeps its queued tail (see below).
    workflow.update_columns(state: "cancelled", started_at: 10.minutes.ago, finished_at: 6.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(plan(result, :cancel_terminal_workflow_active_descendants)).to have_attributes(auto_executable: true)
    expect(queued_tail.reload).to have_attributes(
      state: "cancelled",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    expect(queued_tail.details).to include(
      "cancelled_by" => "terminal_workflow_cleanup",
      "cancelled_reason" => "cancel_terminal_workflow_active_descendants",
      "cancelled_workflow_id" => workflow.id,
      "cancelled_workflow_state" => "cancelled",
      "cancelled_source_step_id" => failed_step.id,
      "cancelled_source_step_kind" => "grader_collect"
    )
  end

  # Decided (failed Workflow tails): Workflow#fail! keeps the queued tail so
  # Retry-from-failed-step can continue through it. The reconciler used to
  # cancel it a minute later (~127 repairs a week), and a tail Step that had
  # a Run could then not be revived by the retry.
  describe "a failed Workflow's queued tail" do
    def failed_workflow_with_tail
      failed_step = Step.create!(workflow: workflow, kind: "grader_collect", position: 2)
      tail = Step.create!(workflow: workflow, kind: "summarize", position: 3)
      step.update!(next_step: failed_step)
      failed_step.update!(next_step: tail)
      step.update_columns(state: "succeeded", started_at: 10.minutes.ago, finished_at: 9.minutes.ago)
      run.update_columns(state: "succeeded", started_at: 10.minutes.ago, finished_at: 9.minutes.ago)
      failed_step.update_columns(state: "failed", started_at: 8.minutes.ago, finished_at: 7.minutes.ago)
      tail.update_columns(state: "queued", started_at: nil, finished_at: nil)
      workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 6.minutes.ago)
      tail
    end

    it "is left for Retry-from-failed-step" do
      tail = failed_workflow_with_tail

      result = reconcile_and_execute(workflow_id: workflow.id)

      expect(kind(result, :cleanup_blocked_by_active_descendants)).to be_nil
      expect(tail.reload).to be_queued
    end

    it "loses a live Run but keeps its queued Step" do
      tail = failed_workflow_with_tail
      tail_run = tail.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)

      result = reconcile_and_execute(workflow_id: workflow.id)

      expect(kind(result, :cleanup_blocked_by_active_descendants)).to be_present
      expect(tail_run.reload).to be_cancelled
      expect(tail.reload).to be_queued
    end
  end

  it "cancels a persisted running Step under a terminal Workflow even when its latest Run is already terminal" do
    isolated_workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed", finished_at: 10.minutes.ago)
    isolated_step = Step.create!(
      workflow: isolated_workflow,
      kind: "grader",
      position: 0,
      state: "running",
      started_at: 15.minutes.ago,
      finished_at: nil
    )
    isolated_run = Run.create!(job: job, step: isolated_step, trigger_kind: "initial", state: "cancelled", finished_at: 10.minutes.ago)

    result = reconcile_and_execute(workflow_id: isolated_workflow.id)
    issue = kind(result, :cleanup_blocked_by_active_descendants)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_terminal_workflow_active_descendants"
    )
    expect(issue.affected_ids[:step_ids]).to eq([ isolated_step.id ])
    expect(issue.affected_ids[:run_ids]).to eq([])
    expect(plan(result, :cancel_terminal_workflow_active_descendants)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: isolated_workflow.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_terminal_workflow_active_descendants, isolated_workflow))
    expect(isolated_step.reload).to have_attributes(
      state: "cancelled",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    expect(isolated_step.details).to include(
      "cancelled_by" => "terminal_workflow_cleanup",
      "cancelled_reason" => "cancel_terminal_workflow_active_descendants",
      "cancelled_workflow_id" => isolated_workflow.id,
      "cancelled_workflow_state" => "failed"
    )
    expect(isolated_run.reload).to be_cancelled
  end

  it "does not surface a terminal-workflow-with-active-descendants issue from an unrelated Job on a job-scoped reconcile" do
    ensure_solid_queue_test_tables!
    other_job = Factories.job(agent_provider: "claude")
    other_workflow = other_job.latest_workflow
    other_step = other_workflow.first_step
    other_run = other_step.runs.first
    other_run.update_columns(state: "running", started_at: 1.minute.ago, last_heartbeat_at: 1.minute.ago)
    other_step.update_columns(state: "succeeded", started_at: other_run.started_at, finished_at: other_run.started_at)
    other_workflow.update_columns(state: "succeeded", started_at: other_run.started_at, finished_at: other_run.started_at)

    result = reconcile(job_id: job.id)

    expect(result.issues.map(&:affected_ids)).to all(
      satisfy { |affected| Array(affected[:job_ids]).exclude?(other_job.id) && Array(affected[:workflow_ids]).exclude?(other_workflow.id) }
    )

    global_result = reconcile
    expect(global_result.issues).to include(
      have_attributes(
        kind: "cleanup_blocked_by_active_descendants",
        affected_ids: include(run_ids: [ other_run.id ])
      )
    )
  end

  it "still classifies a stale running Run under a normal active Workflow through the default job-scoped scan" do
    ensure_solid_queue_test_tables!
    run.update_columns(
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    step.update_columns(state: "running", started_at: run.started_at)
    workflow.update_columns(state: "running", started_at: run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(job_id: job.id)
    issue = kind(result, :running_run_without_live_worker_evidence)

    expect(issue).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: true,
      recommended_repair_action: "fail_run_as_worker_died"
    )
    expect(issue.affected_ids[:run_ids]).to eq([ run.id ])
  end

  # Operators see these actions in order. Other steps, such as diagnostics, may interleave.
  def worker_recovery_steps(repair_plan)
    repair_plan.execution_steps.grep(/Run#fail!|ResumeWorkflowEnqueuer|RetryFailedStepEnqueuer|RetryWorkflowEnqueuer/)
  end

  it "plans session resume after a stale running agent Run loses its worker" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    ProviderSession.create!(resumable: agent_run, provider: "claude", session_id: "session-1", transcript_jsonl: "{}\n")
    agent_step.update_columns(state: "running", started_at: agent_run.started_at)
    workflow.update_columns(state: "running", started_at: agent_run.started_at)
    ensure_solid_queue_test_tables!

    result = reconcile(run_id: agent_run.id)
    repair_plan = plan(result, :mark_worker_died_and_resume_failed_step)

    expect(repair_plan).to have_attributes(auto_executable: true, target_id: agent_run.id)
    expect(repair_plan.preconditions).to include("step_agentic" => true, "session_available" => true, "retry_budget_available" => true)
    expect(worker_recovery_steps(repair_plan)).to eq([ "Run#fail!(agent_outcome: worker_died)", "ResumeWorkflowEnqueuer.call" ])
    expect(agent_run.reload.state).to eq("running")
  end

  it "plans only failure for a stale grader Run and schedules its retry separately" do
    step.update_columns(kind: "grader", state: "running", started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago)
    workflow.update_columns(state: "running", started_at: step.started_at)
    run.update_columns(
      state: "running",
      started_at: step.started_at,
      last_heartbeat_at: step.started_at
    )
    ensure_solid_queue_test_tables!
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    # A grader Step is not agentic, so worker death recovers it through a
    # scheduled AutoRetryAttempt rather than the in-place replacement Run an
    # agentic Step gets (Runs::LifecyclePropagation#scheduled_worker_died_step_retry?
    # declines for agentic kinds and for the non-idempotent in-place kinds).
    # The Step keeps its single failed Run and the retry arrives on the queue.
    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.to change { AutoRetryAttempt.where(retry_kind: "failed_step").count }.by(1)

    repair_plan = plan(result, :mark_worker_died)
    expect(repair_plan).to have_attributes(auto_executable: true, target_id: run.id)
    expect(repair_plan.preconditions).to include("run_state" => "running", "no_retry_path_available" => true)
    expect(worker_recovery_steps(repair_plan)).to eq([ "Run#fail!(agent_outcome: worker_died)" ])
    expect(run.reload).to have_attributes(state: "failed", agent_outcome: "worker_died")
    expect(step.reload.runs.pluck(:id)).to eq([ run.id ])
    expect(AutoRetryAttempt.find_by!(retry_kind: "failed_step").run_id).to eq(run.id)
    expect(result.repair_executions.map(&:action)).to include("mark_worker_died")
    expect(JobLog.where(run: run).pluck(:chunk)).to include(a_string_including("applied", repair_plan.action, run.slug, "worker_died"))
  end

  it "defers repair execution on transient database lock timeouts" do
    run.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    stale_plan = WorkEngine::RepairPlanner::Plan.new(
      issue_kind: "queued_run_without_queue_claim",
      action: "reenqueue_run",
      auto_executable: true,
      target_type: "Run",
      target_id: run.id,
      affected_ids: { run_ids: [ run.id ] },
      execution_steps: [ "Run#reenqueue!" ],
      preconditions: {},
      reason: "stale plan computed before a transient lock"
    )
    policy = WorkEngine::RepairExecutor::Policies::ReenqueueRun.new(plan: stale_plan, now: Time.current)
    # Inject contention only on this Run's row, leaving audit writes available.
    allow(Lineage).to receive(:lock!).and_call_original
    allow(Lineage).to receive(:lock!).with(run, any_args).and_raise(ActiveRecord::LockWaitTimeout)

    execution = policy.execute

    expect(execution).to have_attributes(status: "skipped", action: "reenqueue_run", target_id: run.id)
    expect(JobLog.where(run: run).pluck(:chunk)).to include(a_string_including("skipped", execution.action, execution.message))
  end

  it "auto-fails a stale running prepare Run whose SolidQueue job failed with ProcessPrunedError" do
    step.update_columns(kind: "prepare", state: "running", started_at: 10.minutes.ago)
    workflow.update_columns(state: "running", started_at: step.started_at)
    run.update_columns(
      state: "running",
      started_at: step.started_at,
      last_heartbeat_at: 4.minutes.ago
    )
    solid_queue_run_job(run, failed: true, error: { exception_class: "SolidQueue::Processes::ProcessPrunedError" }.to_json)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile_and_execute(run_id: run.id)

    issue = kind(result, :running_run_without_live_worker_evidence)
    expect(issue.evidence.dig("solid_queue", "error")).to include("ProcessPrunedError")
    expect(plan(result, :mark_worker_died)).to have_attributes(auto_executable: true, target_id: run.id)
    expect(run.reload).to have_attributes(state: "failed", agent_outcome: "worker_died")
  end

  it "reconciles a running grader Step whose Run already failed and resumes the queued tail" do
    next_step = Step.create!(workflow: workflow, kind: "grader", position: 1)
    step.update!(kind: "grader", next_step: next_step)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(
      state: "failed",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 9.minutes.ago,
      finished_at: 8.minutes.ago
    )
    RunFailureClassification.create!(
      run: run,
      classification: "database_connection_error",
      retryable: true,
      confidence: 0.95,
      reason: "Too many connections",
      classified_at: 8.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_present
    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :reconcile_step_from_terminal_run)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: step.id
    )
    expect(step.reload).to be_failed
    expect(next_step.reload).to be_queued
    expect(next_step.runs.last).to have_attributes(state: "queued", job_id: job.id)
    expect(result.repair_executions).to include(repair_execution(:reconcile_step_from_terminal_run, step))
  end

  # Regression: a burst of grader Runs on a merge train failed with
  # git_transport_transient. Each scheduled an in-place step retry (5 minute
  # backoff) and left its Step running to wait for it; the reconciler failed
  # every one of those Steps within a minute because only worker_died retries
  # were exempt, throwing the retries away.
  it "leaves a running Step alone while an in-place git_transport_transient retry is pending" do
    next_step = Step.create!(workflow: workflow, kind: "grader", position: 1)
    step.update!(kind: "grader", next_step: next_step)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    RunFailureClassification.create!(
      run: run,
      classification: "git_transport_transient",
      retryable: true,
      confidence: 0.95,
      reason: "early EOF",
      classified_at: 1.minute.ago
    )
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "git_transport_transient",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 4.minutes.from_now
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_nil
    expect(step.reload).to be_running
    expect(next_step.reload.runs).to be_empty
  end

  # Regression: a grader shard's worker died under resource pressure. Its
  # in-place retry was scheduled from the grader's recovery declaration, but
  # the reconciler's guard only knew a fixed classification list, failed the
  # Step before the retry fired, and failed the whole grading with it.
  it "leaves a running Step alone while an in-place retry for a worker that died under resource pressure is pending" do
    next_step = Step.create!(workflow: workflow, kind: "grader", position: 1)
    step.update!(kind: "grader", next_step: next_step)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 3.minutes.ago)
    RunFailureClassification.create!(
      run: run,
      classification: "worker_died_under_resource_pressure",
      retryable: true,
      confidence: 0.95,
      reason: "worker disappeared under memory pressure",
      classified_at: 3.minutes.ago
    )
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: "claude",
      failure_classification: "worker_died_under_resource_pressure",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 2.minutes.from_now
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_nil
    expect(step.reload).to be_running
  end

  # The same hold on a Workflow's last Step: its only Run is failed, so the
  # projected Step state is terminal and the Workflow looked as if nothing
  # were left. The repair then reported "No terminal outcome could be
  # inferred; operator review is required" on every pass until the retry ran.
  it "does not report a Workflow with nothing left while its last Step waits for an in-place retry" do
    workflow.steps.where.not(id: step.id).delete_all
    step.update!(kind: "grader", next_step: nil)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    run.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    RunFailureClassification.create!(
      run: run, classification: "git_transport_transient", retryable: true,
      confidence: 0.95, reason: "early EOF", classified_at: 1.minute.ago
    )
    AutoRetryAttempt.create!(
      job: job, workflow: workflow, run: run, agent_provider: "claude",
      failure_classification: "git_transport_transient", retry_kind: "failed_step",
      attempt_number: 1, scheduled_at: 4.minutes.from_now
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_without_active_descendants)).to be_nil
    expect(result.repair_executions.map(&:status)).not_to include("failed")
    expect(workflow.reload).to be_running
    expect(step.reload).to be_running
  end

  # Production: an operator retried a failed Job; the retry reopened the
  # Workflow and requeued summarize behind a fresh grade round. The reconciler
  # saw summarize queued with only the old attempt's cancelled Run, cancelled
  # it and the publication tail, and the Workflow failed again.
  it "leaves a queued Step alone when its Workflow was reopened after its last Run ended" do
    next_step = Step.create!(workflow: workflow, kind: "pr_open", position: 1)
    step.update!(kind: "summarize", next_step: next_step)
    workflow.update_columns(state: "running", started_at: 3.hours.ago)
    step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(state: "cancelled", started_at: 3.hours.ago, finished_at: 3.hours.ago)
    StateTransition.create!(
      subject: workflow, from_state: "failed", to_state: "running", event_name: "reopen",
      source: "operator", created_at: 2.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_nil
    expect(step.reload).to be_queued
    expect(next_step.reload).to be_queued
  end

  it "retries a queued Step whose Run failed retryably before the Step could start" do
    next_step = Step.create!(workflow: workflow, kind: "agent_rebase", position: 1)
    step.update!(kind: "auto_rebase", next_step: next_step)
    job.update_columns(state: "running", started_at: 30.minutes.ago)
    workflow.update_columns(trigger_kind: "rebase", state: "running", started_at: 30.minutes.ago)
    step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(
      state: "failed",
      started_at: nil,
      last_heartbeat_at: nil,
      finished_at: 20.minutes.ago
    )
    RunFailureClassification.create!(
      run: run,
      classification: "database_lock",
      retryable: true,
      confidence: 0.95,
      reason: "connection exhaustion: Too many connections",
      classified_at: 20.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    issue = kind(result, :running_step_with_terminal_runs)
    expect(issue).to be_present
    expect(issue.evidence).to include("step_state" => "queued", "terminal_run_id" => run.id, "terminal_run_state" => "failed")
    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :reconcile_step_from_terminal_run)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: step.id
    )
    # The Run's failure is classified retryable (database_lock), so the repair
    # reconciles the Step forward rather than backwards: it queues a
    # replacement Run and leaves the Workflow and Job running. Failing the Job
    # over connection exhaustion is what this used to do, and it is the thing
    # retry classification exists to avoid.
    expect(step.reload).to be_queued
    expect(step.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])
    expect(workflow.reload).to be_running
    expect(job.reload).to be_running
    expect(result.repair_executions).to include(repair_execution(:reconcile_step_from_terminal_run, step))
  end

  # Regression: between preflight waves a main-branch repair has no running
  # descendants, and a failed preflight grader made the reconciler fail the
  # whole Workflow while its later waves and collector were still queued.
  it "leaves a running workflow alone when only an advance-on-failure grader failed" do
    collect = Step.create!(workflow: workflow, kind: "preflight_grader_collect", position: 2)
    queued_grader = Step.create!(workflow: workflow, kind: "preflight_grader", position: 1, next_step: collect, details: { "name" => "e2e" })
    step.update!(kind: "preflight_grader", details: { "name" => "rspec-ci-serial" }, next_step: queued_grader)
    job.update_columns(state: "running", started_at: 30.minutes.ago)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    run.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_nil
    expect(workflow.reload).to be_running
  end

  # NY26 (decided A): the repair replays the cascade the lost dispatch would
  # have run, StepDispatcher.fail_from(failed_step), instead of hard-failing.
  # A retryable infrastructure failure re-runs the Step, as it would have.
  it "replays the lost cascade for a running workflow with a failed step and a queued tail" do
    pr_open = Step.create!(workflow: workflow, kind: "pr_open", position: 1)
    step.update!(kind: "test_plan", next_step: pr_open)
    job.update_columns(state: "running", started_at: 30.minutes.ago)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    pr_open.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "error",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )
    RunFailureClassification.create!(
      run: run,
      classification: "agent_resume_unavailable",
      retryable: true,
      confidence: 0.9,
      reason: "provider resume session unavailable",
      classified_at: 15.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_present
    expect(plan(result, :fail_workflow_from_failed_step)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(workflow.reload).to be_running
    expect(step.reload).to be_queued
    expect(step.runs.count).to eq(2)
    expect(step.runs.reorder(id: :desc).first).to be_queued
    expect(pr_open.reload).to be_queued
    expect(result.repair_executions).to include(repair_execution(:fail_workflow_from_failed_step, workflow))
  end

  it "hard-fails a running workflow whose failed step the cascade would not retry" do
    pr_open = Step.create!(workflow: workflow, kind: "pr_open", position: 1)
    step.update!(kind: "test_plan", next_step: pr_open)
    job.update_columns(state: "running", started_at: 30.minutes.ago)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    pr_open.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(state: "failed", agent_outcome: "error", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(plan(result, :fail_workflow_from_failed_step)).to be_present
    expect(workflow.reload).to be_failed
    expect(job.reload).to be_failed
    expect(step.reload).to be_failed
    expect(step.runs.count).to eq(1)
    expect(result.repair_executions).to include(repair_execution(:fail_workflow_from_failed_step, workflow))
  end

  it "does not fail a manually restarted grade loop because of superseded loop failures" do
    old_loop_id = SecureRandom.uuid
    new_loop_id = SecureRandom.uuid
    workflow.update!(
      chain_template: [
        {
          "type" => "retry_until",
          "max_iterations" => 2,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        },
        { "type" => "step", "kind" => "summarize" }
      ]
    )

    old_fanout = step
    old_fanout.update!(
      kind: "grader_fanout",
      position: 1,
      iteration: 1,
      loop_id: old_loop_id,
      details: {
        "superseded_by_manual_grade_loop_restart" => true,
        Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true
      }
    )
    old_collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 2,
      state: "failed",
      iteration: 1,
      loop_id: old_loop_id,
      details: {
        "superseded_by_manual_grade_loop_restart" => true,
        Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true
      }
    )
    new_fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 3, state: "queued", iteration: 1, loop_id: new_loop_id)
    new_collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 4, state: "queued", iteration: 1, loop_id: new_loop_id)
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 5, state: "queued")
    old_fanout.update!(next_step: old_collect)
    old_collect.update!(next_step: new_fanout)
    new_fanout.update!(next_step: new_collect)
    new_collect.update!(next_step: summarize)

    job.update_columns(state: "running", started_at: 30.minutes.ago)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    old_fanout.update_columns(state: "failed", started_at: 25.minutes.ago, finished_at: 20.minutes.ago)
    run.update_columns(state: "failed", started_at: 25.minutes.ago, finished_at: 20.minutes.ago)
    old_collect.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "failed",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_nil
    expect(plan(result, :fail_workflow_from_failed_step)).to be_nil
    expect(workflow.reload).to be_running
    expect(job.reload).to be_running
    expect(new_fanout.reload).to be_queued
    expect(new_collect.reload).to be_queued
  end

  it "continues a failed grader_collect loop iteration when retry budget remains" do
    retry_workflow = Workflow.create!(
      job: job,
      trigger_kind: "initial",
      chain_template: [
        {
          "type" => "retry_until",
          "max_iterations" => 2,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        },
        { "type" => "step", "kind" => "summarize" }
      ]
    )
    grader_fanout = Step.create!(workflow: retry_workflow, kind: "grader_fanout", position: 0, iteration: 1, loop_id: "grade-loop")
    grader_collect = Step.create!(workflow: retry_workflow, kind: "grader_collect", position: 1, iteration: 1, loop_id: "grade-loop")
    summarize = Step.create!(workflow: retry_workflow, kind: "summarize", position: 2)
    grader_fanout.update!(next_step_id: grader_collect.id)
    grader_collect.update!(next_step_id: summarize.id)

    job.update_columns(state: "running", started_at: 30.minutes.ago)
    retry_workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    grader_fanout.update_columns(state: "succeeded", started_at: 25.minutes.ago, finished_at: 20.minutes.ago)
    grader_collect.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    grader_collect.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: retry_workflow.trigger_kind,
      agent_provider: retry_workflow.agent_provider,
      state: "failed",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: retry_workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_present
    expect(plan(result, :continue_loop_iteration_from_failed_step)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: grader_collect.id
    )
    expect(plan(result, :fail_workflow_from_failed_step)).to be_nil
    expect(retry_workflow.reload).to be_running

    next_iteration = retry_workflow.steps.where(loop_id: "grade-loop", iteration: 2).order(:position).to_a
    expect(next_iteration.map(&:kind)).to eq(%w[ implement grader_fanout grader_collect ])
    expect(grader_collect.reload.next_step).to eq(next_iteration.first)
    expect(next_iteration.last.next_step).to eq(summarize)
    expect(next_iteration.first.runs.count).to eq(1)
    expect(result.repair_executions).to include(repair_execution(:continue_loop_iteration_from_failed_step, grader_collect))
  end

  it "fails a workflow from failed grader_collect once retry budget is exhausted" do
    retry_workflow = Workflow.create!(
      job: job,
      trigger_kind: "initial",
      chain_template: [
        {
          "type" => "retry_until",
          "max_iterations" => 1,
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        },
        { "type" => "step", "kind" => "summarize" }
      ]
    )
    grader_fanout = Step.create!(workflow: retry_workflow, kind: "grader_fanout", position: 0, iteration: 1, loop_id: "grade-loop")
    grader_collect = Step.create!(workflow: retry_workflow, kind: "grader_collect", position: 1, iteration: 1, loop_id: "grade-loop")
    summarize = Step.create!(workflow: retry_workflow, kind: "summarize", position: 2)
    grader_fanout.update!(next_step_id: grader_collect.id)
    grader_collect.update!(next_step_id: summarize.id)

    job.update_columns(state: "running", started_at: 30.minutes.ago)
    retry_workflow.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    grader_fanout.update_columns(state: "succeeded", started_at: 25.minutes.ago, finished_at: 20.minutes.ago)
    grader_collect.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    grader_collect.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: retry_workflow.trigger_kind,
      agent_provider: retry_workflow.agent_provider,
      state: "failed",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: retry_workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_present
    expect(plan(result, :continue_loop_iteration_from_failed_step)).to be_nil
    expect(plan(result, :fail_workflow_from_failed_step)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: retry_workflow.id
    )
    expect(retry_workflow.reload).to be_failed
    expect(job.reload).to be_failed
  end

  # A failed grader_collect in a retry_until loop feeds the next iteration's
  # repair. While that iteration is still running the failure belongs to the
  # loop, and reporting it for operator review on every pass was false signal
  # in production until a later iteration finally succeeded.
  describe "a nonretryable grader_collect failure inside a retry_until loop" do
    let(:loop_id) { "grade-loop" }
    let!(:repair) do
      Step.create!(workflow: workflow, kind: "implement", position: step.position + 1, loop_id: loop_id, iteration: 2)
    end

    before do
      job.update_columns(state: "running")
      workflow.update_columns(state: "running", started_at: 20.minutes.ago, finished_at: nil)
      step.update_columns(kind: "grader_collect", loop_id: loop_id, iteration: 1, state: "failed",
                          started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
      run.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
      run.create_run_failure_classification!(classification: "grader_failure", retryable: false, confidence: 0.9,
                                             reason: "A configured grader command failed.", classified_at: 15.minutes.ago)
    end

    it "is not flagged while the loop's next iteration is still consuming it" do
      repair.update_columns(state: "running", started_at: 10.minutes.ago)

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
      expect(plan(result, :operator_review_nonretryable_failure)).to be_nil
    end

    it "is not flagged while the loop's expanded failure branch is still running" do
      repair.update_columns(loop_id: nil, iteration: 0, state: "queued")
      step.update_columns(details: { "retry_until_failure_branch_expanded" => true })

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    end

    it "is still flagged when the loop has nothing left that can consume it" do
      repair.update_columns(state: "succeeded", started_at: 10.minutes.ago, finished_at: 5.minutes.ago)

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :nonretryable_semantic_git_failure)).to be_present
    end

    it "is still flagged once the workflow has failed" do
      repair.update_columns(state: "cancelled", finished_at: 5.minutes.ago)
      workflow.update_columns(state: "failed", finished_at: 5.minutes.ago)

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :nonretryable_semantic_git_failure)).to be_present
    end
  end

  # merge_train_land raises BaseMoved when the base branch moves under a graded
  # integration branch, and the try branch rebases, carries the grade across a
  # clean rebase and lands again. In production the reconciler kept failing the
  # workflow seconds after the rebase succeeded, while the final land step was
  # still waiting on host admission: a failed Step with no active Run looks
  # exactly like an orphaned failure.
  it "leaves a workflow alone while an expanded try failure branch is still recovering" do
    rebase = Step.create!(workflow: workflow, kind: "merge_train_rebase", position: 1)
    land_again = Step.create!(workflow: workflow, kind: "merge_train_land_after_rebase", position: 2)
    step.update!(
      kind: "merge_train_land",
      next_step: rebase,
      details: {
        "try_branch_expanded" => true,
        "try_branch_failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE
      }
    )
    rebase.update!(next_step: land_again)
    job.update_columns(state: "queued", started_at: nil)
    workflow.update_columns(state: "queued", started_at: nil, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    run.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    rebase.update_columns(state: "succeeded", started_at: 14.minutes.ago, finished_at: 13.minutes.ago)
    land_again.update_columns(state: "queued", started_at: nil, finished_at: nil)
    attach_work_unit(workflow, state: "queued")

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_workflow_with_failed_step)).to be_nil
    expect(plan(result, :fail_workflow_from_failed_step)).to be_nil
    expect(workflow.reload).not_to be_failed
    expect(job.reload).not_to be_failed
  end

  it "fails a workflow whose expanded try failure branch has itself failed" do
    rebase = Step.create!(workflow: workflow, kind: "merge_train_rebase", position: 1)
    land_again = Step.create!(workflow: workflow, kind: "merge_train_land_after_rebase", position: 2)
    step.update!(
      kind: "merge_train_land",
      next_step: rebase,
      details: {
        "try_branch_expanded" => true,
        "try_branch_failure_code" => Steps::MergeTrainLand::BaseMoved::FAILURE_CODE
      }
    )
    rebase.update!(next_step: land_again)
    job.update_columns(state: "queued", started_at: nil)
    workflow.update_columns(state: "queued", started_at: nil, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    run.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    rebase.update_columns(state: "succeeded", started_at: 14.minutes.ago, finished_at: 13.minutes.ago)
    land_again.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "failed",
      started_at: 12.minutes.ago,
      finished_at: 11.minutes.ago
    )
    land_again.update_columns(state: "failed", started_at: 12.minutes.ago, finished_at: 11.minutes.ago)
    attach_work_unit(workflow, state: "queued")

    result = reconcile_and_execute(workflow_id: workflow.id)

    issue = kind(result, :queued_workflow_with_failed_step)
    expect(issue).to be_present
    expect(issue.evidence["failed_step_id"]).to eq(land_again.id)
    expect(workflow.reload).to be_failed
  end

  it "fails a queued workflow that already has a failed step and a queued tail" do
    pr_open = Step.create!(workflow: workflow, kind: "pr_open", position: 1)
    step.update!(kind: "prepare", next_step: pr_open)
    job.update_columns(state: "queued", started_at: nil)
    workflow.update_columns(state: "queued", started_at: nil, finished_at: nil)
    step.update_columns(state: "failed", started_at: 20.minutes.ago, finished_at: 15.minutes.ago)
    pr_open.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "error",
      started_at: 20.minutes.ago,
      finished_at: 15.minutes.ago
    )
    attach_work_unit(workflow, state: "queued")

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_workflow_with_failed_step)).to be_present
    expect(plan(result, :fail_workflow_from_failed_step)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(workflow.reload).to be_failed
    expect(job.reload).to be_failed
    expect(step.reload).to be_failed
    expect(pr_open.reload).to be_queued
    expect(result.repair_executions).to include(repair_execution(:fail_workflow_from_failed_step, workflow))
  end

  it "reconciles a running Step whose only Run already succeeded" do
    next_step = Step.create!(workflow: workflow, kind: "grader_collect", position: 1)
    step.update!(kind: "grader", next_step: next_step)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago)
    step.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    next_step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.update_columns(
      state: "succeeded",
      started_at: 10.minutes.ago,
      last_heartbeat_at: 9.minutes.ago,
      finished_at: 8.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :running_step_with_terminal_runs)).to be_present
    expect(plan(result, :reconcile_step_from_terminal_run)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: step.id
    )
    expect(step.reload).to be_succeeded
    expect(next_step.reload.runs.last).to have_attributes(state: "queued", job_id: job.id)
    expect(result.repair_executions).to include(repair_execution(:reconcile_step_from_terminal_run, step))
  end

  it "resumes a running workflow whose succeeded step did not create a run for the queued successor" do
    prepare = workflow.steps.order(:position).second
    step.update!(next_step: prepare)
    job.update_columns(state: "landing", started_at: 30.minutes.ago)
    workflow.update_columns(trigger_kind: "auto_merge", state: "running", started_at: 30.minutes.ago)
    step.update_columns(kind: "mergeability_preflight", state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    prepare.runs.delete_all
    prepare.update_columns(state: "queued", started_at: nil, finished_at: nil, created_at: 30.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_present
    expect(plan(result, :resume_queued_step)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: prepare.id
    )
    expect(prepare.reload.runs.last).to have_attributes(state: "queued", job_id: job.id, trigger_kind: "auto_merge")
    expect(result.repair_executions).to include(repair_execution(:resume_queued_step, prepare))
  end

  # Regression: a repair moved HEAD while an optional review panel was
  # mid-review; the barrier cancelled the in-flight member as superseded
  # without cascading, and the next member waited behind it forever. Three
  # Jobs sat "running" for a day with nothing running and nothing reported.
  it "resumes the panel member queued behind a review the barrier superseded" do
    workflow.update_columns(state: "running", started_at: 2.hours.ago)
    workflow.steps.destroy_all
    create = lambda do |kind, position, state, details = {}|
      workflow.steps.create!(kind: kind, position: position, state: state, details: details, created_at: 2.hours.ago)
    end
    repair = create.call("implement", 0, "succeeded")
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded", head_sha: "b" * 40, finished_at: 1.hour.ago)
    fanout = create.call("security_review", 1, "succeeded",
      { "panel_fanout" => true, "panel_id" => "panel", "review_evidence_superseded" => true })
    superseded = create.call("security_review", 2, "cancelled",
      { "panel_member" => true, "panel_id" => "panel", "provider" => "claude", "review_evidence_superseded" => true })
    superseded.update_columns(cancellation_reason: "implementation_head_changed")
    waiting = create.call("security_review", 3, "queued",
      { "panel_member" => true, "panel_id" => "panel", "provider" => "claude" })
    collect = create.call("review_panel_collect", 4, "queued",
      { "panel_review_kind" => "security_review", "panel_id" => "panel", "reviewed_head_sha" => "b" * 40 })
    [ repair, fanout, superseded, waiting, collect ].each_cons(2) { |left, right| left.update!(next_step_id: right.id) }

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_present
    expect(plan(result, :resume_queued_step)).to have_attributes(auto_executable: true, target_id: waiting.id)
    expect(waiting.reload.runs.last).to be_present
  end

  # Regression: a failed workflow's cleanup cancelled a review loop's repair
  # mid-run; retrying the failed reviewer reopened the workflow but left that
  # repair cancelled, and once the retried branch finished nothing ran again.
  it "revives a step its failure cleanup cancelled once the reopened workflow goes idle" do
    workflow.update_columns(state: "running", started_at: 3.hours.ago)
    workflow.steps.destroy_all
    create = lambda do |kind, position, state, details = {}|
      workflow.steps.create!(kind: kind, position: position, state: state, details: details, created_at: 3.hours.ago)
    end
    review = create.call("adversarial_review", 0, "succeeded")
    review.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded",
      started_at: 2.hours.ago, finished_at: 2.hours.ago)
    repair = create.call("implement", 1, "cancelled", {
      "cancelled_by" => "terminal_workflow_cleanup", "cancelled_workflow_id" => workflow.id,
      "cancelled_reason" => "cancel_terminal_workflow_active_descendants"
    })
    repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "cancelled",
      started_at: 2.hours.ago, finished_at: 2.hours.ago)
    next_review = create.call("adversarial_review", 2, "queued")
    [ review, repair, next_review ].each_cons(2) { |left, right| left.update!(next_step_id: right.id) }

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :reopened_workflow_stranded_by_cleanup)).to be_present
    expect(plan(result, :revive_cleanup_cancelled_step)).to have_attributes(auto_executable: true, target_id: repair.id)
    expect(repair.reload).to be_queued
    expect(repair.details).not_to include("cancelled_by")
    expect(repair.runs.where(state: "queued")).to exist
    expect(next_review.reload.runs).to be_empty
  end

  # A failure's cleanup cancels the grade loop's queued collector; a manual
  # grade-loop restart then supersedes the whole old loop and inserts a new
  # one. The old collector still carries the cleanup marker. Reviving it
  # would rerun a loop the operator replaced, beside the new one.
  it "never revives a cleanup-cancelled step of a grade loop a restart superseded" do
    workflow.update_columns(state: "running", started_at: 3.hours.ago)
    workflow.steps.destroy_all
    create = lambda do |kind, position, state, details = {}|
      workflow.steps.create!(kind: kind, position: position, state: state, details: details, created_at: 3.hours.ago)
    end
    implement = create.call("implement", 0, "succeeded")
    implement.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded",
      started_at: 2.hours.ago, finished_at: 2.hours.ago)
    old_collect = create.call("grader_collect", 1, "cancelled", {
      "cancelled_by" => "terminal_workflow_cleanup", "cancelled_workflow_id" => workflow.id,
      "cancelled_reason" => "cancel_terminal_workflow_active_descendants",
      "superseded_by_manual_grade_loop_restart" => true,
      Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true
    })
    old_collect.update_columns(loop_id: "old-loop", iteration: 1)
    new_collect = create.call("grader_collect", 2, "succeeded", { "manual_grade_loop_restart" => true })
    new_collect.update_columns(loop_id: "new-loop", iteration: 1)
    new_collect.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "succeeded",
      started_at: 1.hour.ago, finished_at: 1.hour.ago)
    tail = create.call("adversarial_review", 3, "queued")
    [ implement, old_collect, new_collect, tail ].each_cons(2) { |left, right| left.update!(next_step_id: right.id) }

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :reopened_workflow_stranded_by_cleanup)).to be_blank
    expect(old_collect.reload).to be_cancelled
    expect(old_collect.runs).to be_empty
  end

  it "leaves a cleanup-cancelled step alone in a run-scoped pass while another step has work in flight" do
    workflow.update_columns(state: "running", started_at: 3.hours.ago)
    workflow.steps.destroy_all
    repair = workflow.steps.create!(kind: "implement", position: 1, state: "cancelled", created_at: 3.hours.ago, details: {
      "cancelled_by" => "terminal_workflow_cleanup", "cancelled_workflow_id" => workflow.id
    })
    cancelled_run = repair.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "cancelled",
      started_at: 2.hours.ago, finished_at: 2.hours.ago)
    active = workflow.steps.create!(kind: "adversarial_review", position: 0, state: "running", created_at: 3.hours.ago)
    active.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "running", started_at: 1.minute.ago,
      last_heartbeat_at: Time.current)

    result = reconcile_and_execute(run_id: cancelled_run.id)

    expect(kind(result, :reopened_workflow_stranded_by_cleanup)).to be_nil
    expect(repair.reload).to be_cancelled
  end

  it "names the gate when a queued step without a run stays deferred" do
    prepare = workflow.steps.order(:position).second
    step.update!(next_step: prepare)
    job.update_columns(state: "landing", started_at: 30.minutes.ago)
    workflow.update_columns(trigger_kind: "auto_merge", state: "running", started_at: 30.minutes.ago)
    step.update_columns(kind: "mergeability_preflight", state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    prepare.runs.delete_all
    prepare.update_columns(state: "queued", started_at: nil, finished_at: nil, created_at: 30.minutes.ago)
    allow(WorkUnits::DeferredPhaseResume).to receive(:call).and_return(
      WorkUnits::DeferredPhaseResume::Result.new(
        workflow: workflow, run: nil, work_unit: nil, status: "blocked", reason: "landing_slot_held"
      )
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(result.repair_executions).to include(repair_execution(:resume_queued_step, prepare, status: "skipped"))
    expect(prepare.reload.runs).to be_empty
  end

  it "resumes a grader collector after a semantic failure and a replacement grader success" do
    workflow.steps.destroy_all
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 0, state: "succeeded")
    semantic_failure = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 1,
      state: "failed",
      details: { "name" => "frontend-lint", "required" => true },
      depends_on_ids: [ fanout.id ]
    )
    replacement_success = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 2,
      state: "succeeded",
      details: { "name" => "rspec", "required" => true },
      depends_on_ids: [ fanout.id ]
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 3,
      state: "queued",
      created_at: 30.minutes.ago,
      depends_on_ids: [ semantic_failure.id, replacement_success.id ]
    )
    fanout.update!(next_step: semantic_failure)
    semantic_failure.update!(next_step: collect)
    replacement_success.update!(next_step: collect)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    attach_work_unit(workflow, state: "running") unless workflow.work_unit

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_present
    expect(plan(result, :resume_queued_step)).to have_attributes(auto_executable: true, target_id: collect.id)
    expect(collect.reload.runs.count).to eq(1)
    expect(semantic_failure.reload).to be_failed
  end

  # A resume creates a Run that immediately needs the workspace, so resuming
  # into one this pass just reported missing can only fail. When a power cut
  # took three compute nodes down, this plan fired every ~30 seconds for four
  # hours at a machine that was switched off.
  it "waits instead of resuming a queued step when the same pass reports the workspace missing" do
    prepare = workflow.steps.order(:position).second
    later = workflow.steps.order(:position).third
    step.update!(next_step: prepare)
    job.update_columns(state: "landing", started_at: 30.minutes.ago)
    workflow.update_columns(
      trigger_kind: "auto_merge", state: "running", started_at: 30.minutes.ago,
      worker_hostname: nil, worker_storage_key: nil
    )
    step.update_columns(kind: "mergeability_preflight", state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 30.minutes.ago, finished_at: 29.minutes.ago)
    prepare.runs.delete_all
    prepare.update_columns(state: "queued", started_at: nil, finished_at: nil, created_at: 30.minutes.ago)
    # A queued Run elsewhere keeps the workflow live, which is what makes the
    # reconciler judge the workspace missing rather than leave the workflow
    # alone -- the shape the stuck merge train was in.
    later.runs.create!(
      job: job, user: job.user, trigger_kind: "auto_merge",
      agent_provider: workflow.agent_provider, state: "queued"
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :workspace_missing)).to be_present
    expect(kind(result, :queued_step_without_run)).to be_present
    expect(plan(result, :resume_queued_step)).to be_nil
    expect(plan(result, :recover_missing_workspace)).to have_attributes(auto_executable: true)
    expect(prepare.reload.runs).to be_empty
  end

  # Regression: a review panel's fanout Step succeeds as soon as it has spawned
  # its members; the Workflow's latest verdict is still the previous
  # iteration's "needs_work". The dispatcher leaves the loop decision to the
  # panel's collect Step, but the reconciler flagged the fanout every minute
  # while the members were still reviewing, and every repair was skipped.
  it "leaves a review-panel fanout to its collect Step" do
    panel_job = Factories.job_record(user: job.user, repository: job.repository, state: "running", started_at: 30.minutes.ago)
    panel_workflow = Workflow.create!(
      job: panel_job, trigger_kind: "initial", state: "running", started_at: 30.minutes.ago,
      chain_template: [
        { "type" => "step", "kind" => "implement" },
        { "type" => "loop", "max_iterations" => 2, "steps" => %w[ implement adversarial_review ] }
      ],
      artifacts: {
        "adversarial_review_iterations" => [
          { "iteration" => 1, "critique" => "Missing edge-case coverage.", "verdict" => "needs_work" }
        ]
      }
    )
    implement = Step.create!(workflow: panel_workflow, kind: "implement", position: 0, iteration: 2,
                             loop_id: "review-loop", state: "succeeded", finished_at: 20.minutes.ago)
    fanout = Step.create!(workflow: panel_workflow, kind: "adversarial_review", position: 1, iteration: 2,
                          loop_id: "review-loop", state: "succeeded", finished_at: 19.minutes.ago,
                          details: { "panel_fanout" => true })
    member = Step.create!(workflow: panel_workflow, kind: "adversarial_review", position: 2, iteration: 2,
                          loop_id: "review-loop", state: "running", started_at: 19.minutes.ago,
                          details: { "panel_member" => true })
    implement.update!(next_step: fanout)
    fanout.update!(next_step: member)
    member.runs.create!(job: panel_job, trigger_kind: "initial", agent_provider: panel_workflow.agent_provider,
                        state: "running", started_at: 19.minutes.ago, last_heartbeat_at: 10.seconds.ago)

    result = reconcile(workflow_id: panel_workflow.id)

    expect(kind(result, :succeeded_review_loop_needs_work_without_repair)).to be_nil
  end

  it "materializes a mandatory adversarial review repair when success propagation was interrupted" do
    review_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "running",
      started_at: 30.minutes.ago
    )
    review_workflow = Workflow.create!(
      job: review_job,
      trigger_kind: "initial",
      state: "running",
      started_at: 30.minutes.ago,
      chain_template: [
        { "type" => "step", "kind" => "implement" },
        { "type" => "loop", "max_iterations" => 2, "steps" => %w[ implement adversarial_review ] },
        {
          "type" => "retry_until",
          "repair" => %w[ implement ],
          "check" => %w[ grader_fanout grader_collect ],
          "repair_first" => false
        }
      ],
      artifacts: {
        "adversarial_review_iterations" => [
          { "iteration" => 1, "critique" => "Missing edge-case coverage.", "verdict" => "needs_work" }
        ]
      }
    )
    initial_implement = Step.create!(
      workflow: review_workflow,
      kind: "implement",
      position: 0,
      state: "succeeded",
      started_at: 30.minutes.ago,
      finished_at: 29.minutes.ago
    )
    review = Step.create!(
      workflow: review_workflow,
      kind: "adversarial_review",
      position: 1,
      iteration: 1,
      loop_id: "review-loop",
      state: "succeeded",
      started_at: 29.minutes.ago,
      finished_at: 28.minutes.ago
    )
    grader_fanout = Step.create!(
      workflow: review_workflow,
      kind: "grader_fanout",
      position: 2,
      iteration: 1,
      loop_id: "grade-loop",
      created_at: 28.minutes.ago
    )
    grader_collect = Step.create!(
      workflow: review_workflow,
      kind: "grader_collect",
      position: 3,
      iteration: 1,
      loop_id: "grade-loop",
      created_at: 28.minutes.ago
    )
    initial_implement.update!(next_step: review)
    review.update!(next_step: grader_fanout)
    grader_fanout.update!(next_step: grader_collect)
    review_run = review.runs.create!(
      job: review_job,
      trigger_kind: review_workflow.trigger_kind,
      agent_provider: review_workflow.agent_provider,
      state: "succeeded",
      started_at: 29.minutes.ago,
      finished_at: 28.minutes.ago
    )

    result = reconcile_and_execute(workflow_id: review_workflow.id)

    expect(kind(result, :succeeded_review_loop_needs_work_without_repair)).to be_present
    expect(plan(result, :resume_review_loop_repair)).to have_attributes(
      auto_executable: true,
      target_type: "Step",
      target_id: review.id
    )
    repair = review_workflow.reload.steps.find_by!(kind: "implement", loop_id: "review-loop", iteration: 2)
    expect(repair).to be_queued
    expect(repair.runs.last).to have_attributes(state: "queued", job_id: review_job.id)
    expect(review.reload.next_step).to eq(repair)
    expect(repair.next_step).to eq(
      review_workflow.steps.find_by!(kind: "adversarial_review", loop_id: "review-loop", iteration: 2)
    )
    expect(result.repair_executions).to include(repair_execution(:resume_review_loop_repair, review))
    expect(review_run.reload).to be_succeeded
  end

  it "does not resume a queued step whose predecessor has not succeeded" do
    prepare = workflow.steps.order(:position).second
    step.update!(next_step: prepare)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    step.update_columns(state: "running", started_at: 30.minutes.ago, finished_at: nil)
    prepare.runs.delete_all
    prepare.update_columns(state: "queued", started_at: nil, finished_at: nil, created_at: 30.minutes.ago)

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(kind(result, :queued_step_without_run)).to be_nil
    expect(plan(result, :resume_queued_step)).to be_nil
    expect(prepare.reload.runs).to be_empty
  end

  it "executes stale running agent session resume after marking worker_died" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    ProviderSession.create!(resumable: agent_run, provider: "claude", session_id: "session-1", transcript_jsonl: "{}\n")
    agent_step.update_columns(state: "running", started_at: agent_run.started_at)
    workflow.update_columns(state: "running", started_at: agent_run.started_at)
    ensure_solid_queue_test_tables!

    # An agentic Step recovers from worker death as in-place replacement work:
    # the dead Run fails as worker_died and the dispatcher re-queues the Step
    # with a fresh Run. The repair finds that work already present and declines
    # to stack an AutoRetryAttempt on top of it ("worker_died failure already
    # created active replacement work"), so counting attempts no longer
    # describes the recovery. Non-agentic Steps still take the attempt path.
    expect {
      reconcile_and_execute(run_id: agent_run.id)
    }.to change { agent_step.runs.count }.by(1)

    expect(agent_run.reload).to have_attributes(state: "failed", agent_outcome: "worker_died")
    expect(agent_step.reload).to be_queued
    expect(agent_step.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])
  end

  it "executes stale running workspace retry after marking worker_died" do
    ensure_solid_queue_test_tables!
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    agent_step.update_columns(state: "running", started_at: agent_run.started_at)
    workflow.update_columns(state: "running", started_at: agent_run.started_at)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    # An agentic Step recovers from worker death as in-place replacement work:
    # the dead Run fails as worker_died and the dispatcher re-queues the Step
    # with a fresh Run. The repair finds that work already present and declines
    # to stack an AutoRetryAttempt on top of it ("worker_died failure already
    # created active replacement work"), so counting attempts no longer
    # describes the recovery. Non-agentic Steps still take the attempt path.
    expect {
      reconcile_and_execute(run_id: agent_run.id)
    }.to change { agent_step.runs.count }.by(1)

    expect(agent_run.reload).to have_attributes(state: "failed", agent_outcome: "worker_died")
    expect(agent_step.reload).to be_queued
    expect(agent_step.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])
  end

  it "does not schedule a second resume_failed_step retry for repeated reconciler passes over the same worker-died agentic Run" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    ProviderSession.create!(resumable: agent_run, provider: "claude", session_id: "session-1", transcript_jsonl: "{}\n")
    agent_step.update_columns(state: "running", started_at: agent_run.started_at)
    workflow.update_columns(state: "running", started_at: agent_run.started_at)
    ensure_solid_queue_test_tables!

    reconcile_and_execute(run_id: agent_run.id)
    expect(agent_step.reload.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])

    # The guard this example exists for: repeated reconciler passes over the
    # same worker-died Run must not pile up more work. An agentic Step now
    # recovers as in-place replacement work rather than an AutoRetryAttempt, so
    # the thing that must not duplicate is the queued replacement Run. The
    # original hazard is unchanged -- a repair that re-fires on every pass
    # because its own evidence of "already handled" has been consumed.
    expect {
      3.times { reconcile_and_execute(run_id: agent_run.id) }
    }.not_to change { agent_step.reload.runs.count }

    expect(agent_step.runs.order(:id).pluck(:state)).to eq([ "failed", "queued" ])
    expect(AutoRetryAttempt.count).to eq(0)
  end

  it "does not schedule a second failed_step retry for repeated reconciler passes over the same worker-died grader_fanout Run" do
    # A grader Step normally schedules bounded worker_died replacement retries
    # through Runs::LifecyclePropagation. Exhaust that budget first so this
    # Run's failure escalates to the same
    # reconciler-driven mark_worker_died_and_retry_failed_step path an
    # agentic Run would use.
    step.update_columns(kind: "grader", next_step_id: nil)
    Run::WORKER_DIED_STEP_MAX_RETRIES.times do |index|
      prior_run = step.runs.create!(
        job: job,
        trigger_kind: workflow.trigger_kind,
        agent_provider: workflow.agent_provider,
        state: "failed",
        # Created before `run`: the newest Run controls a failed Step.
        created_at: run.created_at - (Run::WORKER_DIED_STEP_MAX_RETRIES - index).hours,
        finished_at: (Run::WORKER_DIED_STEP_MAX_RETRIES - index).hours.ago
      )
      RunFailureClassification.create!(
        run: prior_run,
        classification: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION,
        retryable: true,
        confidence: 0.9,
        reason: "worker process disappeared",
        classified_at: prior_run.finished_at
      )
    end
    workflow.update_columns(state: "running", started_at: 20.minutes.ago)
    step.update_columns(state: "running", started_at: 20.minutes.ago)
    run.update_columns(
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    ensure_solid_queue_test_tables!
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    reconcile_and_execute(run_id: run.id)
    first_attempt = AutoRetryAttempt.find_by!(run: run, retry_kind: "failed_step")
    first_attempt.update!(performed_at: Time.current)

    expect {
      3.times { reconcile_and_execute(run_id: run.id) }
    }.not_to change { AutoRetryAttempt.count }

    expect(run.reload).to have_attributes(state: "failed", agent_outcome: "worker_died")
    expect(AutoRetryAttempt.where(run: run).count).to eq(1)
    expect(first_attempt.reload).to have_attributes(performed_at: be_present, skipped_reason: nil)
  end

  it "does not fail a detached Run inside grace or a Run with a live spawned process" do
    fresh = step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: 30.seconds.ago
    )
    live_step = workflow.steps.find_by!(kind: "implement")
    live = live_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "running",
      started_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago,
      last_heartbeat_at: (Run::STALE_HEARTBEAT_THRESHOLD + 5.minutes).ago
    )
    SpawnedProcess.create!(
      run: live,
      workflow: workflow,
      kind: "agent",
      command: "codex exec",
      hostname: "worker-1",
      started_at: 5.minutes.ago,
      last_chunk_at: 30.seconds.ago
    )
    step.update_columns(state: "running", started_at: fresh.started_at)
    live_step.update_columns(state: "running", started_at: live.started_at)
    workflow.update_columns(state: "running", started_at: live.started_at)

    result = reconcile_and_execute(workflow_id: workflow.id)

    affected_run_ids = result.issues
      .select { |issue| issue.kind == "running_run_without_live_worker_evidence" }
      .flat_map { |issue| issue.affected_ids.fetch(:run_ids, []) }
    expect(affected_run_ids).to include(fresh.id)
    expect(affected_run_ids).not_to include(live.id)
    expect(fresh.reload.state).to eq("running")
    expect(live.reload.state).to eq("running")
  end

  it "classifies a queued Workflow without a first Run" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :queued_workflow_without_first_run)

    expect(issue.safe_to_auto_repair).to eq(true)
    expect(issue.recommended_repair_action).to eq("start_workflow")
    expect(plan(result, :start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  # Production: two queued Workflows were planned for start_workflow every
  # pass for 52 minutes, and each repair recorded only "workflow start
  # remained blocked". The launcher knew why; the repair dropped it, so the
  # hold the classifier missed could not be identified afterwards.
  it "records why a planned workflow start remained blocked" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    result = reconcile(workflow_id: workflow.id)
    expect(plan(result, :start_workflow)).to be_present
    allow(WorkUnits::Launcher).to receive(:start!).and_return(
      WorkUnits::Launcher::Result.new(workflow: workflow, run: nil, intent: nil, work_unit: nil,
                                      status: "blocked", reason: "landing_slot_unavailable", gate_result: nil)
    )

    executions = WorkEngine::RepairExecutor.call(result: result)

    start = executions.find { |execution| execution.action == "start_workflow" }
    expect(start.status).to eq("skipped")
    expect(start.message).to include("landing_slot_unavailable")
  end

  # StepDispatcher.start_workflow returns without a Run, and without recording
  # a start block, while a provider routing hold is active or the Job is in
  # Coding Mode. The classifier saw no start block and planned start_workflow
  # every pass; every one came back "workflow start remained blocked" (F176).
  it "waits instead of starting a queued Workflow under a provider routing hold" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    rule = ProviderRoutingRule.create!(
      scope_type: "repository", scope_id: job.repository.id, task_key: "initial", candidates: [],
      conditions: { usage: { provider: "codex", remaining_percent_less_than: 10 } },
      action: { type: "hold", resumption: { mode: "when_conditions_clear" } }
    )
    ProviderRoutingHold.create!(
      workflow: workflow, provider_routing_rule: rule, resumption_mode: "when_conditions_clear",
      reason: "Low usage", condition_evidence: { "matched" => true },
      matched_scope: { "source_scope" => "repository" }, next_reevaluation_at: 5.minutes.from_now
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :queued_workflow_without_first_run)

    expect(issue).to have_attributes(safe_to_auto_repair: false, recommended_repair_action: "wait_for_start_block_to_clear")
    expect(issue.evidence).to include("start_hold" => StepDispatcher::PROVIDER_ROUTING_HOLD_REASON)
    expect(plan(result, :start_workflow)).to be_nil
  end

  it "waits instead of starting a queued Workflow whose Job is in Coding Mode" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    job.update_columns(state: "coding")
    allow(Feature).to receive(:coding_mode_enabled?).and_return(true)

    issue = kind(reconcile(workflow_id: workflow.id), :queued_workflow_without_first_run)

    expect(issue).to have_attributes(safe_to_auto_repair: false, recommended_repair_action: "wait_for_start_block_to_clear")
    expect(issue.evidence).to include("start_hold" => StepDispatcher::CODING_MODE_HOLD_REASON)
  end

  it "classifies explicit dependency or stack start blocks as wait-only" do
    run.destroy!
    prerequisite = Factories.job_record(user: job.user, repository: job.repository, issue_number: 99, state: "queued")
    JobDependency.create!(job: job, depends_on_job: prerequisite, source: "manual")
    update_columns_with_artifacts(workflow, state: "queued",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    attach_work_unit(
      workflow,
      blocked_reason: "stack_dependencies_not_ready",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :dependency_stack_start_block)

    expect(issue.severity).to eq("info")
    expect(issue.safe_to_auto_repair).to eq(false)
    expect(issue.recommended_repair_action).to eq("wait_for_dependency_or_stack_readiness")
    expect(issue.check_after).to be_present
    expect(issue.evidence.fetch("unsatisfied_dependencies")).to be_present
    expect(plan(result, :wait_for_dependency_or_stack_readiness).auto_executable).to eq(false)
  end

  it "classifies WorkUnit-only admission start blocks as wait-only" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    unit = attach_work_unit(
      workflow,
      blocked_reason: "admission_control",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "reason" => "predicted_budget_pressure_high" }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :resource_admission_start_block)

    expect(issue).to have_attributes(
      severity: "info",
      safe_to_auto_repair: false,
      recommended_repair_action: "wait_for_resource_admission"
    )
    expect(issue.affected_ids[:work_unit_ids]).to eq([ unit.id ])
    expect(issue.evidence).to include(
      "work_unit_id" => unit.id,
      "work_unit_blocked_reason" => "admission_control",
      "start_blocked_reason" => "admission_control"
    )
    expect(plan(result, :wait_for_resource_admission)).to have_attributes(auto_executable: false, target_id: unit.id)
  end

  it "rechecks expired WorkUnit-only admission start blocks by starting the workflow again" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    attach_work_unit(workflow, blocked_reason: "admission_control", blocked_until: 1.minute.ago)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :resource_admission_start_block)).to be_nil
    expect(kind(result, :queued_workflow_without_first_run)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "start_workflow"
    )
    expect(plan(result, :start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  it "rechecks start blocks with missing retry metadata instead of waiting indefinitely" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 22.hours.ago,
      updated_at: 22.hours.ago,
      artifacts: { "start_blocked_reason" => "admission_control" }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: "admission_control",
      blocked_until: nil,
      blocked_details: { "start_blocked_reason" => "admission_control" }
    )

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :resource_admission_start_block)).to be_nil
    expect(kind(result, :queued_workflow_without_first_run)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "start_workflow",
      check_after: nil
    )
    expect(plan(result, :start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  it "keeps manual pauses with missing retry metadata wait-only" do
    run.destroy!
    job.update_columns(manual_paused: true)
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 22.hours.ago,
      updated_at: 22.hours.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MANUAL_PAUSE_REASON,
        "start_blocked_details" => {
          "action" => "manual_unpause_required",
          "reason" => StepDispatcher::MANUAL_PAUSE_REASON
        }
      }
    )
    step.update_columns(state: "queued")
    unit = attach_work_unit(
      workflow,
      blocked_reason: StepDispatcher::MANUAL_PAUSE_REASON,
      blocked_until: nil,
      blocked_details: { "reason" => StepDispatcher::MANUAL_PAUSE_REASON }
    )

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :queued_workflow_without_first_run)).to have_attributes(
      safe_to_auto_repair: false,
      recommended_repair_action: "wait_for_start_block_to_clear",
      check_after: nil
    )
    issue = kind(result, :main_health_start_block)
    expect(issue).to have_attributes(
      safe_to_auto_repair: false,
      recommended_repair_action: "wait_for_main_health",
      check_after: nil
    )
    expect(issue.evidence.fetch("start_blocked_reason")).to eq(StepDispatcher::MANUAL_PAUSE_REASON)
    # A waiting plan's target is the owning WorkUnit when the Workflow has one:
    # the pause lives on the unit, and the unit is what an operator resumes.
    expect(plan(result, :wait_for_main_health)).to have_attributes(
      auto_executable: false,
      target_type: "WorkUnit",
      target_id: unit.id
    )
    expect(plan(result, :start_workflow)).to be_nil
  end

  it "rechecks stale dependency or stack start blocks once dependencies are ready" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 6.minutes.ago,
      updated_at: 6.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON,
        "start_blocked_next_check_at" => 1.minute.ago.iso8601
      }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: "stack_dependencies_not_ready",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :dependency_stack_start_block)).to be_nil
    expect(kind(result, :stale_dependency_start_block)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_stale_start_block_and_start_workflow"
    )
    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  it "classifies a stale dependency start block as repairable when dependencies are satisfied" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: StepDispatcher::STACK_BLOCK_REASON,
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :stale_dependency_start_block)

    expect(issue.safe_to_auto_repair).to eq(true)
    expect(issue.recommended_repair_action).to eq("clear_stale_start_block_and_start_workflow")
    expect(issue.evidence.fetch("execution_dependencies_satisfied")).to eq(true)
    expect(issue.evidence.fetch("unsatisfied_dependencies")).to eq([])
    expect(kind(result, :dependency_stack_start_block)).to be_nil
    expect(kind(result, :queued_workflow_without_first_run)).to be_nil
    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  it "does not clear a dependency block while an upstream approval remains withdrawn" do
    parent = Factories.job_with_run(
      user: job.user,
      repository: job.repository,
      issue_number: 601,
      state: "approved",
      approved_at: Time.current,
      approved_via: "operator",
      branch_name: "syrus/issue-601",
      pr_number: 601,
      workflow_attrs: { state: "succeeded" },
      step_attrs: { state: "succeeded" },
      run_attrs: { state: "succeeded", head_sha: SecureRandom.hex(20) }
    )
    parent.unapprove!
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual")
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: "dependency_approval_withdrawn",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :stale_dependency_start_block)).to be_nil
    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to be_nil
  end

  it "repairs a withdrawn-approval dependency block once approval is restored" do
    parent = Factories.job_with_run(
      user: job.user,
      repository: job.repository,
      issue_number: 602,
      state: "approved",
      approved_at: Time.current,
      approved_via: "operator",
      branch_name: "syrus/issue-602",
      pr_number: 602,
      workflow_attrs: { state: "succeeded" },
      step_attrs: { state: "succeeded" },
      run_attrs: { state: "succeeded", head_sha: SecureRandom.hex(20) }
    )
    parent.unapprove!
    parent.approve!(via: "operator")
    # The block being repaired is the Workflow artifact, not the approval: the
    # stored start_blocked_reason still says the parent's approval was
    # withdrawn, and that is no longer true. For the block to be *stale* the
    # dependency also has to be satisfiable again, and approval alone does not
    # do that outside a shared Epic -- SatisfactionModes::Success wants the
    # parent closed successfully (or same_epic_dependency_approved?). So land
    # the parent, leaving the withdrawn-approval artifact behind as the one
    # obsolete thing for the reconciler to clear.
    parent.update_columns(state: "closed", finished_at: 1.minute.ago, closure_reason: "pr_merged")
    JobDependency.create!(job: job, depends_on_job: parent, source: "manual")
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: "dependency_approval_withdrawn",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::WITHDRAWN_APPROVAL_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :stale_dependency_start_block)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_stale_start_block_and_start_workflow"
    )
    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
  end

  it "keeps an Epic-blocked child waiting for production after merge and repairs a missed delivery event" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    upstream = Factories.job_record(user: job.user, repository: job.repository, issue_number: 503, state: "closed", closure_reason: "pr_merged")
    stage = SyrusYml::DeploymentStage.new(name: "production", label: "Production", tag: "prod", tag_pattern: nil)
    allow(RepoDeploymentStagesReader).to receive(:for_repository).with(job.repository).and_return(
      RepoDeploymentStagesReader::Result.new(stages: [ stage ], source: ".syrus.yml", note: nil)
    )
    EpicDependency.create!(epic: epic, depends_on_job: upstream, satisfaction_mode: "deployment_stage",
                           required_deployment_stage_name: "production")
    child = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 504, state: "blocked_by_epic")
    expect(kind(reconcile_and_execute(job_id: child.id), :releasable_epic_blocked_job)).to be_nil
    expect(child.reload).to be_blocked_by_epic

    # Bypass the delivery callback to simulate a missed wake-up.
    JobDeploymentStageStatus.insert_all!([ { job_id: upstream.id, stage_name: "production", reached_at: Time.current } ])
    expect(kind(reconcile_and_execute(job_id: child.id), :releasable_epic_blocked_job)).to be_present
    expect(child.reload).to be_queued
  end

  it "releases an Epic-blocked child job once the Epic is in progress and dependencies are satisfied" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    parent = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 501, state: "approved", pr_number: 501)
    child = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 502, state: "blocked_by_epic")
    JobDependency.create!(job: child, depends_on_job: parent, source: "manual")

    result = reconcile_and_execute(job_id: child.id)

    issue = kind(result, :releasable_epic_blocked_job)
    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "release_epic_blocked_job"
    )
    expect(plan(result, :release_epic_blocked_job)).to have_attributes(auto_executable: true, target_id: child.id)
    expect(child.reload).to be_queued
    expect(child.workflows.where.not(state: "cancelled")).to exist
  end

  it "does not release an Epic-blocked child job while job dependencies remain unsatisfied" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    parent = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 503, state: "running")
    child = Factories.job_record(user: job.user, repository: job.repository, epic: epic, issue_number: 504, state: "blocked_by_epic")
    JobDependency.create!(job: child, depends_on_job: parent, source: "manual")

    result = reconcile_and_execute(job_id: child.id)

    expect(kind(result, :releasable_epic_blocked_job)).to be_nil
    expect(child.reload).to be_blocked_by_epic
    expect(child.workflows).to be_empty
  end

  it "repairs a stale WorkUnit-only dependency start block by unblocking it and starting the workflow" do
    run.destroy!
    workflow.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    step.update_columns(state: "queued")
    unit = attach_work_unit(workflow, blocked_reason: "stack_dependencies_not_ready", blocked_until: 3.minutes.from_now)

    result = reconcile_and_execute(workflow_id: workflow.id)

    issue = kind(result, :stale_dependency_start_block)
    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_stale_start_block_and_start_workflow"
    )
    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
    expect(unit.reload).to be_queued
    expect(step.runs.count).to eq(1)
    expect(step.runs.sole).to be_queued
  end

  it "repairs a stale dependency start block by clearing it and starting the workflow" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    step.update_columns(state: "queued")
    attach_work_unit(
      workflow,
      blocked_reason: StepDispatcher::STACK_BLOCK_REASON,
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::STACK_BLOCK_REASON }
    )

    result = reconcile_and_execute(workflow_id: workflow.id)

    expect(plan(result, :clear_stale_start_block_and_start_workflow)).to have_attributes(auto_executable: true, target_id: workflow.id)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
    expect(step.runs.count).to eq(1)
    expect(step.runs.sole).to be_queued
  end

  describe "active WorkUnits on terminal workflows" do
    before do
      run.update_columns(state: "succeeded", finished_at: 1.hour.ago)
      step.update_columns(state: "succeeded")
    end

    it "flags a unit that still holds locks after its workflow failed" do
      workflow.update_columns(state: "failed", finished_at: 1.hour.ago)
      attach_work_unit(workflow, state: "running")

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :active_work_unit_terminal_workflow_locks)).to be_present
    end

    # The blocked unit holding the Job lock is the hold an agent-blocked
    # workflow is meant to have; calling it stale asked operators to retire
    # it, which would let other work start on a Job still waiting on them.
    it "does not flag the Job lock an agent-blocked workflow deliberately keeps" do
      workflow.update_columns(state: "blocked", finished_at: 1.hour.ago)
      attach_work_unit(workflow, state: "blocked")

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :active_work_unit_terminal_workflow_locks)).to be_nil
    end

    it "does not report the Job as running without runtime work while it waits on that block" do
      job.update_columns(state: "running", updated_at: 2.hours.ago)
      workflow.update_columns(state: "blocked", finished_at: 1.hour.ago)
      attach_work_unit(workflow, state: "blocked")

      result = reconcile(job_id: job.id)

      expect(kind(result, :job_without_active_runtime_work)).to be_nil
    end

    it "still reports a running Job whose only workflow failed" do
      job.update_columns(state: "running", updated_at: 2.hours.ago)
      workflow.update_columns(state: "failed", finished_at: 1.hour.ago)

      result = reconcile(job_id: job.id)

      expect(kind(result, :job_without_active_runtime_work)).to be_present
    end
  end

  it "reports an Epic child waiting for its sibling as waiting its turn, not as main health" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::EPIC_SIBLING_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    attach_work_unit(
      workflow,
      blocked_reason: StepDispatcher::EPIC_SIBLING_BLOCK_REASON,
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::EPIC_SIBLING_BLOCK_REASON }
    )
    epic = Factories.epic(repository: job.repository, user: job.user, epic_dependency_policy: "linear", state: "in_progress")
    job.update!(epic:)
    sibling = Factories.job_with_run(repository: job.repository, user: job.user, issue_number: 97, epic:, state: "running",
      workflow_attrs: { state: "running" }, step_attrs: { state: "running" }, run_attrs: { state: "running" })
    expect(sibling.latest_workflow).to be_running

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :main_health_start_block)).to be_nil
    issue = kind(result, :serialized_start_block)
    expect(issue).to have_attributes(severity: "info", safe_to_auto_repair: false, recommended_repair_action: "wait_for_turn")
    expect(plan(result, :wait_for_turn).auto_executable).to eq(false)
  end

  it "classifies main-health start blocks with the matching wait-only action" do
    run.destroy!
    job.repository.update!(main_branch_health_enabled: true, main_branch_repair_blocks_work: true, ci_health: "broken", landing_paused: true)
    update_columns_with_artifacts(workflow, state: "queued",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    attach_work_unit(
      workflow,
      blocked_reason: "main_branch_health",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :main_health_start_block)

    expect(issue.severity).to eq("info")
    expect(issue.safe_to_auto_repair).to eq(false)
    expect(issue.recommended_repair_action).to eq("wait_for_main_health")
    expect(plan(result, :wait_for_main_health).auto_executable).to eq(false)
  end

  it "classifies workflow admission budget start blocks as resource admission, not main health" do
    run.destroy!
    update_columns_with_artifacts(workflow, state: "queued",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601,
        "start_blocked_details" => { "reason" => "predicted_budget_pressure_high" }
      }
    )
    attach_work_unit(
      workflow,
      blocked_reason: "admission_control",
      blocked_until: 3.minutes.from_now,
      blocked_details: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "reason" => "predicted_budget_pressure_high"
      }
    )

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :resource_admission_start_block)

    expect(issue.severity).to eq("info")
    expect(issue.safe_to_auto_repair).to eq(false)
    expect(issue.recommended_repair_action).to eq("wait_for_resource_admission")
    expect(kind(result, :main_health_start_block)).to be_nil
    expect(plan(result, :wait_for_resource_admission).auto_executable).to eq(false)
  end

  it "resumes an expired resource-admission phase pause on a running workflow" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)
    next_step = step.next_step || Step.create!(workflow: workflow, kind: "grader_fanout", position: step.position + 1, state: "queued")
    step.update!(next_step: next_step) unless step.next_step_id == next_step.id
    run.update_columns(state: "succeeded", finished_at: 10.minutes.ago)
    step.update_columns(state: "succeeded", finished_at: 10.minutes.ago)
    next_step.runs.destroy_all
    next_step.update_columns(state: "queued", created_at: 10.minutes.ago, updated_at: 10.minutes.ago)
    update_columns_with_artifacts(workflow, state: "running",
      started_at: 10.minutes.ago,
      artifacts: {
        "pause_reason" => StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
        "pause_kind" => "hard_resource_pressure",
        "pause_started_at" => 10.minutes.ago.iso8601,
        "pause_next_check_at" => 1.minute.ago.iso8601,
        "start_blocked_reason" => StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
        "start_blocked_next_check_at" => 1.minute.ago.iso8601,
        "start_blocked_details" => {
          "phase_step_id" => next_step.id,
          "phase_step_kind" => next_step.kind,
          "phase_step_position" => next_step.position
        }
      }
    )
    attach_work_unit(
      workflow,
      state: "blocked",
      blocked_reason: StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
      blocked_until: 1.minute.ago,
      blocked_details: {
        "start_blocked_reason" => StepDispatcher::PAUSE_REASON_RESOURCE_SAFETY,
        "phase_step_id" => next_step.id,
        "phase_step_kind" => next_step.kind,
        "phase_step_position" => next_step.position
      }
    )

    result = reconcile_and_execute(workflow_id: workflow.id)
    issue = kind(result, :resource_admission_start_block)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: true,
      recommended_repair_action: "resume_deferred_phase"
    )
    expect(plan(result, :resume_deferred_phase)).to have_attributes(auto_executable: true, target_id: workflow.id)
    expect(next_step.runs.reload.count).to eq(1)
    expect(workflow.reload.artifact("start_blocked_reason")).to be_nil
  end

  it "ignores stale main-health start blocks after repository health recovers" do
    run.destroy!
    job.repository.update!(ci_health: "healthy", grader_health: "healthy", landing_paused: false)
    update_columns_with_artifacts(workflow, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    step.update_columns(state: "queued")

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :main_health_start_block)).to be_nil
    expect(kind(result, :queued_workflow_without_first_run)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "start_workflow"
    )
  end

  it "ignores stale main-broken workflow artifacts after repository health recovers" do
    job.repository.update!(ci_health: "healthy", grader_health: "healthy", landing_paused: false)
    update_columns_with_artifacts(workflow, state: "failed",
      finished_at: Time.current,
      artifacts: { "main_broken" => true }
    )

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :main_branch_broken)).to be_nil
  end

  it "classifies Job/Workflow state drift" do
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    job.update_columns(state: "failed")

    result = reconcile(job_id: job.id)
    issue = kind(result, :job_workflow_state_drift)

    expect(issue.recommended_repair_action).to eq("operator_review_state_transition")
    expect(issue.affected_ids[:workflow_ids]).to include(workflow.id)
  end

  # A non-approval-blocking follow-up (rebase, manual review, visual diff)
  # deliberately leaves an implemented Job implemented when it starts
  # (JobLifecyclePropagation.lifts_job_on_start?), so the pair is legal.
  # The drift classifier reported every such run as Job/Workflow drift.
  it "does not report an implemented Job with a running non-approval-blocking follow-up as drift" do
    workflow.update_columns(state: "succeeded", finished_at: 10.minutes.ago)
    workflow.work_unit&.mark_terminal!("succeeded")
    job.update_columns(state: "implemented", pr_number: 42)
    rebase = WorkUnits::Launcher.instantiate(kind: "rebase", job: job)
    rebase.update_columns(state: "running", started_at: 5.minutes.ago)

    result = reconcile(job_id: job.id)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
  end

  it "still reports an implemented Job with a running approval-blocking Workflow as drift" do
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    job.update_columns(state: "implemented", pr_number: 42)

    result = reconcile(job_id: job.id)

    expect(kind(result, :job_workflow_state_drift)).to be_present
  end

  it "classifies failed Jobs with active repair workflows without reporting generic state drift" do
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    workflow.work_unit&.mark_terminal!("failed")
    repair = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: job)
    job.update_columns(state: "failed")

    result = reconcile(job_id: job.id)
    issue = kind(result, :failed_job_active_repair_work)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(issue).to have_attributes(
      severity: "info",
      safe_to_auto_repair: false,
      recommended_repair_action: "monitor_active_repair_work"
    )
    expect(issue.affected_ids[:workflow_ids]).to eq([ repair.id ])
    expect(issue.affected_ids[:work_unit_ids]).to eq([ repair.work_unit.id ])
    expect(plan(result, :monitor_active_repair_work)).to have_attributes(
      auto_executable: false,
      target_type: "Job",
      target_id: job.id
    )
  end

  it "ignores legacy active repair workflows without WorkUnit ownership" do
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    workflow.work_unit&.mark_terminal!("failed")
    Workflows::CiFailure.instantiate(job: job)
    job.update_columns(state: "failed")

    result = reconcile(job_id: job.id)

    expect(kind(result, :failed_job_active_repair_work)).to be_nil
    expect(kind(result, :job_workflow_state_drift)).to be_nil
  end

  it "uses WorkDefinition repair policy when classifying active repair workflows" do
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    workflow.work_unit&.mark_terminal!("failed")
    repair = WorkUnits::Launcher.instantiate(kind: "manual_agentic_run", job: job)
    job.update_columns(state: "failed")

    result = reconcile(job_id: job.id)
    issue = kind(result, :failed_job_active_repair_work)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(issue.affected_ids[:workflow_ids]).to eq([ repair.id ])
    expect(issue.evidence["active_repair_workflows"]).to eq([ [ repair.id, "manual_agentic_run", "queued" ] ])
  end

  it "classifies failed Jobs with active cross-job repair WorkUnit ownership" do
    owner = Factories.job_record(user: job.user, repository: job.repository, state: "failed", issue_number: 701)
    member = Factories.job_record(user: job.user, repository: job.repository, state: "failed", issue_number: 702)
    repair = WorkUnits::Launcher.instantiate(kind: "ci_failure", job: owner)
    repair.work_unit.work_unit_members.create!(job: member, role: "member")

    result = reconcile(job_id: member.id)
    issue = kind(result, :failed_job_active_repair_work)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(issue.affected_ids[:workflow_ids]).to eq([ repair.id ])
    expect(issue.affected_ids[:work_unit_ids]).to eq([ repair.work_unit.id ])
  end

  it "does not classify terminal workflow state drift while active WorkUnit ownership exists" do
    workflow.update_columns(state: "succeeded", finished_at: 5.minutes.ago)
    step.update_columns(state: "succeeded", finished_at: 5.minutes.ago)
    run.update_columns(state: "succeeded", finished_at: 5.minutes.ago)
    job.update_columns(state: "running")
    active_work_unit_for(job, kind: "chat_feedback")

    result = reconcile(job_id: job.id)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(plan(result, :reconcile_job_state)).to be_nil
  end

  it "does not classify implemented jobs with main-health-blocked follow-up workflows as state drift" do
    job.repository.update!(main_branch_health_enabled: true, main_branch_repair_blocks_work: true, ci_health: "broken", grader_health: "healthy", landing_paused: true)
    workflow.update_columns(state: "succeeded", finished_at: 2.minutes.ago)
    step.update_columns(state: "succeeded", finished_at: 2.minutes.ago)
    run.update_columns(state: "succeeded", finished_at: 2.minutes.ago)
    job.update_columns(state: "implemented")
    follow_up = Workflow.create!(
      job: job,
      user: job.user,
      trigger_kind: "ci_failure",
      agent_provider: job.agent_provider,
      state: "queued",
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
        "start_blocked_at" => 5.minutes.ago.iso8601,
        "start_blocked_next_check_at" => 5.minutes.from_now.iso8601
      }
    )
    Step.create!(workflow: follow_up, kind: "prepare", position: 0, state: "queued")
    attach_work_unit(
      follow_up,
      kind: "ci_failure",
      blocked_reason: "main_branch_health",
      blocked_until: 5.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON }
    )

    result = reconcile(job_id: job.id)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(kind(result, :main_health_start_block)).to be_present
  end

  it "auto-defers a landing Job that has no active Workflow" do
    workflow.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    step.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    run.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    job.update!(state: "landing", approved_at: 2.minutes.ago, approved_via: "operator")

    result = reconcile(job_id: job.id)
    issue = kind(result, :landing_job_without_active_runtime_work)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "defer_orphaned_landing_job"
    )
    expect(plan(result, :defer_orphaned_landing_job)).to have_attributes(auto_executable: true, target_id: job.id)

    executed = reconcile_and_execute(job_id: job.id)

    expect(plan(executed, :defer_orphaned_landing_job)).to be_present
    expect(job.reload).to be_approved
  end

  it "auto-defers a landing Job whose active landing Workflow is not WorkUnit-owned" do
    workflow.update_columns(state: "queued", finished_at: nil)
    step.update_columns(state: "queued", started_at: nil, finished_at: nil)
    run.destroy!
    workflow.work_unit&.update!(state: "succeeded", finished_at: 1.minute.ago)
    landing_workflow = Workflows::AutoMerge.instantiate(job: job)
    landing_workflow.update_columns(state: "queued", finished_at: nil)
    job.update!(state: "landing", approved_at: 2.minutes.ago, approved_via: "operator")

    result = reconcile(job_id: job.id)
    issue = kind(result, :landing_job_without_active_runtime_work)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "defer_orphaned_landing_job"
    )
    expect(issue.evidence).to include(
      "latest_workflow_id" => landing_workflow.id,
      "latest_workflow_state" => "queued",
      "latest_workflow_trigger_kind" => "auto_merge"
    )
  end

  it "does not auto-defer a landing merge-train member owned by a sibling workflow" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    first = Factories.job_record(
      user: job.user,
      repository: job.repository,
      epic: epic,
      state: "landing",
      issue_number: 301,
      pr_number: 401,
      branch_name: "syrus/issue-301"
    )
    second = Factories.job_record(
      user: job.user,
      repository: job.repository,
      epic: epic,
      state: "landing",
      issue_number: 302,
      pr_number: 402,
      branch_name: "syrus/issue-302"
    )
    train = MergeTrain.create!(epic: epic, repository: job.repository, base_branch: job.repository.default_branch)
    MergeTrainMember.create!(merge_train: train, job: first, position: 0)
    MergeTrainMember.create!(merge_train: train, job: second, position: 1)
    train_workflow = Workflows::MergeTrain.instantiate(job: second, artifacts: { "merge_train_id" => train.id })
    train_workflow.update!(state: "queued")
    attach_work_unit(train_workflow, member_jobs: [ first, second ])

    result = reconcile(job_id: first.id)

    expect(kind(result, :landing_job_without_active_runtime_work)).to be_nil

    executed = reconcile_and_execute(job_id: first.id)

    expect(plan(executed, :defer_orphaned_landing_job)).to be_nil
    expect(first.reload).to be_landing
  end

  it "does not auto-defer a landing Job owned by an active landing WorkUnit" do
    workflow.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    step.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    run.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    job.update!(state: "landing", approved_at: 2.minutes.ago, approved_via: "operator")
    intent = WorkIntent.create!(
      kind: "auto_merge",
      state: "requested",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      actor: job.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: "auto_merge",
      state: "blocked",
      repository: job.repository,
      scope_type: "job",
      scope_id: job.id,
      workflow: workflow,
      blocked_reason: "admission_control",
      blocked_until: 2.minutes.from_now,
      blocked_details: { "reason" => "budget_pressure" }
    )
    unit.work_unit_members.create!(job: job, role: "primary")

    result = reconcile(job_id: job.id)

    expect(kind(result, :landing_job_without_active_runtime_work)).to be_nil

    executed = reconcile_and_execute(job_id: job.id)

    expect(plan(executed, :defer_orphaned_landing_job)).to be_nil
    expect(job.reload).to be_landing
  end

  it "repairs a running Job that is owned by active landing work" do
    external_job = Job.create!(
      user: job.user,
      owner_user: job.user,
      repository: job.repository,
      kind: "external_pr",
      state: "implemented",
      issue_number: nil,
      external_pr_number: 2904,
      approved_at: 5.minutes.ago,
      approved_via: "operator"
    )
    external_job.update_columns(state: "running")
    landing_workflow = Workflows::ExternalPrMerge.instantiate(job: external_job)
    landing_workflow.update_columns(state: "running", started_at: 2.minutes.ago)
    attach_work_unit(landing_workflow, kind: "external_pr_merge", state: "running", member_jobs: [ external_job ])

    result = reconcile(job_id: external_job.id)
    issue = kind(result, :landing_work_job_state_drift)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "repair_landing_work_job_state"
    )
    expect(issue.evidence).to include(
      "job_state" => "running",
      "workflow_ids" => [ landing_workflow.id ],
      "workflow_trigger_kinds" => [ "external_pr_merge" ]
    )

    executed = reconcile_and_execute(job_id: external_job.id)

    expect(plan(executed, :repair_landing_work_job_state)).to be_present
    expect(external_job.reload).to be_landing
  end

  it "waits for landing workflows queued without a first Run while admission backoff is active" do
    landing_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "landing",
      issue_number: 2242,
      pr_number: 2181,
      branch_name: "syrus/issue-2242",
      pr_checks_state: "passing",
      github_mergeable_state: "clean",
      github_mergeable: true,
      local_mergeable: true,
      local_mergeable_state: "clean",
      commits_behind_base: 0,
      approved_at: 2.minutes.ago,
      approved_via: "operator"
    )
    auto_merge = Workflows::AutoMerge.instantiate(job: landing_job)
    update_columns_with_artifacts(auto_merge, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => {
          "action" => "delay_until",
          "reason" => "predicted_budget_pressure_high"
        },
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    attach_work_unit(
      auto_merge,
      kind: "auto_merge",
      blocked_reason: "admission_control",
      blocked_until: 3.minutes.from_now,
      blocked_details: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "reason" => "predicted_budget_pressure_high"
      }
    )

    result = reconcile(workflow_id: auto_merge.id)
    issue = kind(result, :landing_start_blocked)

    expect(issue).to have_attributes(
      severity: "info",
      safe_to_auto_repair: false,
      recommended_repair_action: "wait_for_landing_start_block_to_clear"
    )
    expect(issue.evidence).to include(
      "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
      "work_unit_blocked_reason" => "admission_control",
      "start_blocked_details" => include("start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON),
      "landing_queue_entry" => include("position" => 1, "blocked_reason" => nil)
    )
    expect(kind(result, :main_health_start_block)).to be_nil
    expect(kind(result, :queued_workflow_without_first_run)).to be_nil
    expect(plan(result, :wait_for_landing_start_block_to_clear)).to have_attributes(auto_executable: false, target_id: auto_merge.id)

    executed = reconcile_and_execute(workflow_id: auto_merge.id)

    expect(plan(executed, :wait_for_landing_start_block_to_clear)).to be_present
    expect(executed.repair_executions.map(&:status)).to all(eq("skipped"))
    expect(auto_merge.reload).to be_queued
    expect(auto_merge.failure_reason).to be_nil
    expect(landing_job.reload).to be_landing
    expect(landing_job.landing_failure_reason).to be_nil
  end

  it "releases a main-health-blocked landing slot when a fix-main Job is ready" do
    repository = job.repository
    repository.update!(main_branch_health_enabled: true, main_branch_repair_blocks_work: true, auto_merge_enabled: true, ci_health: "broken", landing_paused: true)
    landing_job = Factories.job_record(
      user: job.user,
      repository: repository,
      state: "landing",
      issue_number: 2242,
      pr_number: 2181,
      branch_name: "syrus/issue-2242",
      pr_checks_state: "passing",
      github_mergeable_state: "clean",
      github_mergeable: true,
      local_mergeable: true,
      local_mergeable_state: "clean",
      commits_behind_base: 0,
      approved_at: 2.minutes.ago,
      approved_via: "operator"
    )
    auto_merge = Workflows::AutoMerge.instantiate(job: landing_job)
    update_columns_with_artifacts(auto_merge, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    attach_work_unit(
      auto_merge,
      kind: "auto_merge",
      blocked_reason: "main_branch_health",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON }
    )
    repair_job = ready_main_repair_job!(repository)

    result = reconcile_and_execute(workflow_id: auto_merge.id)
    issue = kind(result, :landing_start_blocked)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "release_landing_slot_for_main_repair"
    )
    expect(issue.evidence).to include(
      "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON,
      "start_blocked_details" => { "start_blocked_reason" => StepDispatcher::MAIN_HEALTH_BLOCK_REASON },
      "main_repair_job_id" => repair_job.id,
      "main_repair_job_slug" => repair_job.slug
    )
    expect(plan(result, :release_landing_slot_for_main_repair)).to have_attributes(auto_executable: true, target_id: auto_merge.id)
    expect(result.repair_executions).to include(repair_execution(:release_landing_slot_for_main_repair, auto_merge))
    expect(repair_job.workflows.where(state: %w[queued running])).to exist
    expect(auto_merge.reload).to be_queued
    expect(landing_job.reload).to be_landing
    expect(repair_job.reload).to be_landing
  end

  it "releases only a stale urgent-blocked repository landing slot and wakes the queue" do
    repository = job.repository
    landing_job = Factories.job_record(user: job.user, repository: repository, state: "landing", priority: "medium")
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_job)
    update_columns_with_artifacts(blocked_workflow, state: "queued",
      created_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => "urgent_job_active",
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    unit = attach_work_unit(
      blocked_workflow,
      kind: "auto_merge",
      state: "blocked",
      blocked_reason: "urgent_job_active",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "start_blocked_reason" => "urgent_job_active" }
    )
    urgent_job = Factories.job_record(user: job.user, repository: repository, state: "approved", priority: "urgent")
    landing_lock = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:repository:%")
    preserved_locks = unit.work_unit_locks.active.where.not(id: landing_lock.id).to_a
    result = nil
    expect {
      result = reconcile_and_execute(workflow_id: blocked_workflow.id)
    }.to have_enqueued_job(LandingQueueProcessorJob).at_least(:once)
    issue = kind(result, :urgent_blocked_landing_slot)

    expect(issue).to have_attributes(safe_to_auto_repair: true, recommended_repair_action: "release_urgent_blocked_landing_slot")
    expect(issue.evidence).to include(
      "lock_owner" => unit.slug,
      "blocked_workflow" => blocked_workflow.slug,
      "urgent_blocker_jobs" => [ include("id" => urgent_job.id, "slug" => urgent_job.slug) ],
      "automatic_action" => "release repository landing lock only",
      "resulting_queue_wake" => "LandingQueueProcessorJob"
    )
    expect(landing_lock.reload).not_to be_active
    expect(preserved_locks.map { |lock| lock.reload.active? }).to all(be(true))
    expect(result.repair_executions).to include(repair_execution(:release_urgent_blocked_landing_slot, unit))

    repeated = reconcile_and_execute(workflow_id: blocked_workflow.id)
    expect(kind(repeated, :urgent_blocked_landing_slot)).to be_nil
  end

  it "skips urgent-blocked slot repair when the urgent blocker clears after planning" do
    repository = job.repository
    landing_job = Factories.job_record(user: job.user, repository: repository, state: "landing", priority: "medium")
    blocked_workflow = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_job)
    update_columns_with_artifacts(blocked_workflow, state: "queued",
      created_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => "urgent_job_active",
        "start_blocked_next_check_at" => 3.minutes.from_now.iso8601
      }
    )
    unit = attach_work_unit(blocked_workflow, kind: "auto_merge", state: "blocked", blocked_reason: "urgent_job_active", blocked_until: 3.minutes.from_now)
    urgent_job = Factories.job_record(user: job.user, repository: repository, state: "approved", priority: "urgent")
    landing_lock = unit.work_unit_locks.active.find_by!("lock_key LIKE ?", "landing:repository:%")
    result = reconcile(workflow_id: blocked_workflow.id)
    repair_plan = plan(result, :release_urgent_blocked_landing_slot)

    urgent_job.update_columns(state: "closed")
    execution = WorkEngine::RepairExecutor::Policies::ReleaseUrgentBlockedLandingSlot.new(plan: repair_plan, now: Time.current).execute

    expect(execution).to have_attributes(status: "skipped", target_id: repair_plan.target_id)
    expect(landing_lock.reload).to be_active
  end

  it "releases a WorkUnit-only main-health-blocked landing slot when a fix-main Job is ready" do
    repository = job.repository
    repository.update!(main_branch_health_enabled: true, main_branch_repair_blocks_work: true, auto_merge_enabled: true, ci_health: "broken", landing_paused: true)
    landing_job = Factories.job_record(
      user: job.user,
      repository: repository,
      state: "landing",
      issue_number: 2243,
      pr_number: 2182,
      branch_name: "syrus/issue-2243",
      pr_checks_state: "passing",
      github_mergeable_state: "clean",
      github_mergeable: true,
      local_mergeable: true,
      local_mergeable_state: "clean",
      commits_behind_base: 0,
      approved_at: 2.minutes.ago,
      approved_via: "operator"
    )
    auto_merge = WorkUnits::Launcher.instantiate(kind: "auto_merge", job: landing_job)
    auto_merge.update_columns(state: "queued", created_at: 5.minutes.ago, updated_at: 5.minutes.ago)
    attach_work_unit(
      auto_merge,
      kind: "auto_merge",
      blocked_reason: "main_branch_health",
      blocked_until: 3.minutes.from_now,
      blocked_details: { "repository_id" => repository.id }
    )
    repair_job = ready_main_repair_job!(repository)

    result = reconcile_and_execute(workflow_id: auto_merge.id)
    issue = kind(result, :landing_start_blocked)

    expect(issue).to have_attributes(
      severity: "warning",
      safe_to_auto_repair: true,
      recommended_repair_action: "release_landing_slot_for_main_repair"
    )
    expect(issue.evidence).to include(
      "start_blocked_reason" => "main_branch_health",
      "main_repair_job_id" => repair_job.id,
      "work_unit_blocked_reason" => "main_branch_health"
    )
    expect(result.repair_executions).to include(repair_execution(:release_landing_slot_for_main_repair, auto_merge))
    expect(repair_job.workflows.where(state: %w[queued running])).to exist
    expect(auto_merge.reload).to be_queued
    expect(landing_job.reload).to be_landing
    expect(repair_job.reload).to be_landing
  end

  it "retries a landing workflow queued without a first Run once admission backoff is due" do
    landing_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "landing",
      issue_number: 2242,
      pr_number: 2181,
      branch_name: "syrus/issue-2242",
      pr_checks_state: "passing",
      github_mergeable_state: "clean",
      github_mergeable: true,
      local_mergeable: true,
      local_mergeable_state: "clean",
      commits_behind_base: 0,
      approved_at: 2.minutes.ago,
      approved_via: "operator"
    )
    auto_merge = Workflows::AutoMerge.instantiate(job: landing_job)
    update_columns_with_artifacts(auto_merge, state: "queued",
      created_at: 5.minutes.ago,
      updated_at: 5.minutes.ago,
      artifacts: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "start_blocked_details" => {
          "action" => "delay_until",
          "reason" => "predicted_budget_pressure_high"
        },
        "start_blocked_next_check_at" => 1.minute.ago.iso8601
      }
    )
    attach_work_unit(
      auto_merge,
      kind: "auto_merge",
      blocked_reason: "admission_control",
      blocked_until: 1.minute.ago,
      blocked_details: {
        "start_blocked_reason" => StepDispatcher::ADMISSION_BLOCK_REASON,
        "reason" => "predicted_budget_pressure_high"
      }
    )

    result = reconcile_and_execute(workflow_id: auto_merge.id)

    expect(plan(result, :start_workflow)).to have_attributes(auto_executable: true, target_id: auto_merge.id)
    expect(auto_merge.first_step.runs.count).to eq(1)
    expect(auto_merge.first_step.runs.sole).to be_queued
    expect(auto_merge.reload).to be_queued
    expect(landing_job.reload).to be_landing
    expect(landing_job.landing_failure_reason).to be_nil
  end

  it "restores approved ready PRs after a later merge-train start blocker failed the job" do
    approved_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "failed",
      issue_number: 2242,
      pr_number: 2181,
      branch_name: "syrus/issue-2242",
      pr_checks_state: nil,
      github_mergeable_state: "clean",
      github_mergeable: true,
      local_mergeable: true,
      local_mergeable_state: "clean",
      mergeability_head_sha: "approved-head",
      commits_behind_base: 0,
      approved_at: 2.minutes.ago,
      approved_via: "github_review",
      landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED,
      landing_failure_reason: "landing start blocked: workflow admission budget",
      runaway_protection: "too_many_failed_workflows",
      runaway_protection_at: 1.minute.ago
    )
    published = Workflows::Retry.instantiate(job: approved_job)
    published.update!(
      state: "succeeded",
      started_at: 10.minutes.ago,
      finished_at: 5.minutes.ago,
      artifacts: { "publication_branch" => approved_job.branch_name }
    )
    implementation = published.steps.create!(kind: "implement", position: 0, state: "succeeded")
    implementation.runs.create!(job: approved_job, trigger_kind: "retry", state: "succeeded", head_sha: "approved-head")
    failed_train = Workflows::MergeTrain.instantiate(
      job: approved_job,
      artifacts: {
        "merge_train_id" => 123,
        "failure_reason" => "landing start blocked: workflow admission budget",
        "start_blocked_reason" => "landing start blocked: workflow admission budget"
      }
    )
    failed_train.update!(
      state: "failed",
      failure_reason: "landing start blocked: workflow admission budget",
      started_at: nil,
      finished_at: 1.minute.ago
    )

    result = reconcile_and_execute(job_id: approved_job.id)

    expect(plan(result, :reconcile_job_state)).to have_attributes(
      auto_executable: true,
      target_id: approved_job.id
    )
    expect(kind(result, :unambiguous_job_state_drift).evidence).to include(
      "target_state" => "approved"
    )
    expect(approved_job.reload).to be_approved
    expect(approved_job.landing_failure_reason).to eq("landing start blocked: workflow admission budget")
    expect(approved_job.runaway_protection).to be_nil
    expect(approved_job.runaway_protection_at).to be_nil
  end

  it "clears approved landing-start blockers and wakes the landing queue" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    primary = Factories.job_record(user: job.user, repository: job.repository, epic: epic, state: "approved", issue_number: 1, pr_number: 101, branch_name: "syrus/issue-1")
    blocked = [
      primary,
      Factories.job_record(user: job.user, repository: job.repository, epic: epic, state: "approved", issue_number: 2, pr_number: 102, branch_name: "syrus/issue-2")
    ]
    blocked.each_with_index do |member, index|
      member.update!(
        epic: epic,
        state: "approved",
        pr_number: 100 + index,
        branch_name: "syrus/issue-#{index + 1}",
        landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED,
      landing_failure_reason: "landing start blocked: stack dependencies not ready"
      )
    end
    result = reconcile_and_execute(job_id: primary.id)
    issue = kind(result, :approved_job_landing_start_blocked)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_landing_start_blocker_and_wake_queue"
    )
    expect(issue.evidence).to include(
      "active_repository_landing_job_id" => nil,
      "landing_failure_reason" => "landing start blocked: stack dependencies not ready"
    )
    expect(plan(result, :clear_landing_start_blocker_and_wake_queue)).to have_attributes(auto_executable: true, target_id: primary.id)
    expect(result.repair_executions).to include(repair_execution(:clear_landing_start_blocker_and_wake_queue, primary))
    expect(blocked.map { |member| member.reload.landing_failure_reason }).to all(be_nil)
    expect(blocked.map { |member| member.reload.state }).to all(eq("approved"))
    expect(enqueued_jobs.map { |entry| entry[:job] }).to include(LandingQueueProcessorJob)
  end

  it "does not clear an Epic landing-start stack blocker while dependencies remain unresolved" do
    epic = Factories.epic(user: job.user, repository: job.repository, state: "in_progress")
    blocker = Factories.job_record(
      user: job.user,
      repository: job.repository,
      state: "implemented",
      issue_number: 9,
      pr_number: 109,
      branch_name: "syrus/issue-9"
    )
    primary = Factories.job_record(
      user: job.user,
      repository: job.repository,
      epic: epic,
      state: "approved",
      issue_number: 1,
      pr_number: 101,
      branch_name: "syrus/issue-1",
      landing_failure_code: LandingFailureCode::LANDING_START_BLOCKED,
      landing_failure_reason: "landing start blocked: stack dependencies not ready"
    )
    JobDependency.create!(job: primary, depends_on_job: blocker, source: "manual", created_by_user: job.user)

    result = reconcile_and_execute(job_id: primary.id)
    issue = kind(result, :approved_job_landing_start_blocked)

    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "clear_landing_start_blocker_and_wake_queue"
    )
    expect(result.repair_executions).to include(repair_execution(:clear_landing_start_blocker_and_wake_queue, primary, status: "skipped"))
    expect(primary.reload.landing_failure_reason).to eq("landing start blocked: stack dependencies not ready")
    expect(enqueued_jobs.map { |entry| entry[:job] }).not_to include(LandingQueueProcessorJob)
  end

  it "treats a failed Job with a newer queued retry workflow as auto-repairable state drift" do
    workflow.update_columns(
      trigger_kind: "rebase",
      state: "failed",
      started_at: 10.minutes.ago,
      finished_at: 9.minutes.ago,
      created_at: 10.minutes.ago
    )
    retry_workflow = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "queued",
      created_at: 1.minute.ago
    )
    attach_work_unit(retry_workflow, state: "queued", kind: "retry")
    job.update_columns(state: "failed")

    result = reconcile(job_id: job.id)
    issue = kind(result, :unambiguous_job_state_drift)

    expect(kind(result, :job_workflow_state_drift)).to be_nil
    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "reconcile_job_state"
    )
    expect(issue.affected_ids[:workflow_ids]).to eq([ retry_workflow.id ])
    expect(issue.evidence).to include(
      "job_state" => "failed",
      "target_state" => "queued",
      "latest_workflow_state" => "queued"
    )
  end

  # Regression: a failed latest Workflow (retry_available?) with no workspace
  # was flagged critical on every pass, but recover_missing_workspace only acts
  # on a queued or running Workflow, so every repair was skipped ("Workflow is
  # no longer active") -- 113 of the last 150. A retry of that Workflow runs
  # again, and the running Workflow is then recovered through the usual path.
  it "does not flag a failed Workflow's missing workspace the repair cannot act on" do
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 5.minutes.ago, worker_hostname: nil)
    step.update_columns(state: "failed", finished_at: 5.minutes.ago)
    run.update_columns(state: "failed", finished_at: 5.minutes.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(workflow_id: workflow.id)

    expect(workflow.reload).to be_retry_available
    expect(kind(result, :workspace_missing)).to be_nil
  end

  it "classifies missing workspaces for active workflows" do
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: nil)
    step.update_columns(state: "running", started_at: 5.minutes.ago)
    run.update_columns(state: "running", started_at: 5.minutes.ago, last_heartbeat_at: 5.minutes.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(workflow_id: workflow.id)
    issue = kind(result, :workspace_missing)

    expect(issue.severity).to eq("critical")
    expect(issue).to have_attributes(
      recommended_repair_action: "recover_missing_workspace",
      safe_to_auto_repair: true
    )
    expect(plan(result, :recover_missing_workspace)).to have_attributes(auto_executable: true)
  end

  # Grader scratch used to live at <workspace>/.syrus/immutable-checkouts, so
  # a worker that had only ever run a grader for this workflow held a
  # workspace directory with no checkout in it, File.directory? answered
  # "yes", and the missing workspace was never reported.
  it "reports a missing workspace when the worker holds only grader scratch" do
    Dir.mktmpdir("syrus-reconciler-data") do |dir|
      previous_root = ENV["SYRUS_DATA_ROOT"]
      ENV["SYRUS_DATA_ROOT"] = dir
      FileUtils.mkdir_p(ImmutableSourceCheckout.path_for(step).to_s)
      allow(File).to receive(:directory?).and_call_original
      allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)
      workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: nil)
      step.update_columns(state: "running", started_at: 5.minutes.ago)
      run.update_columns(state: "running", started_at: 5.minutes.ago, last_heartbeat_at: 5.minutes.ago)

      result = reconcile(workflow_id: workflow.id)

      expect(kind(result, :workspace_missing)).to be_present
    ensure
      ENV["SYRUS_DATA_ROOT"] = previous_root
      ENV.delete("SYRUS_DATA_ROOT") if previous_root.nil?
    end
  end

  it "does not report missing workspace when a live remote worker owns the workflow" do
    live_worker_queue!("resume-storage-remote", hostname: "syrus-worker-remote")
    workflow.update_columns(state: "running", started_at: 5.minutes.ago, worker_hostname: "syrus-worker-remote", worker_storage_key: "storage-remote")
    step.update_columns(state: "running", started_at: 5.minutes.ago)
    run.update_columns(state: "running", started_at: 5.minutes.ago, last_heartbeat_at: 5.minutes.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :workspace_missing)).to be_nil
    expect(result.snapshot.workspaces[workflow.id]).to include(
      exists: true,
      inspected: false,
      worker_hostname: "syrus-worker-remote",
      worker_storage_key: "storage-remote"
    )
  end

  it "recovers a missing workspace after its recorded storage owner disappears" do
    workflow.update_columns(
      state: "running", started_at: 2.hours.ago,
      worker_hostname: "retired-worker", worker_storage_key: "retired-storage"
    )
    step.update_columns(state: "running", started_at: 2.hours.ago)
    # Silent past the gone-after window: a recent heartbeat would mean the
    # owner was alive moments ago, which is no evidence the workspace is gone.
    run.update_columns(state: "running", started_at: 2.hours.ago, last_heartbeat_at: 45.minutes.ago)
    allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-retired-storage").and_return(false)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :workspace_missing)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "recover_missing_workspace"
    )
    expect(plan(result, :recover_missing_workspace)).to have_attributes(auto_executable: true)
  end

  # A remote worker (the native macOS worker, for one) can miss the
  # two-minute queue-liveness window while busy. The workspace is on its disk,
  # not this one, so a gap must read as "check later": recovering it failed a
  # Run the owner was still preparing, and the owner then launched its agent
  # against an invocation that had already ended.
  it "does not report a remote owner's workspace missing during a heartbeat gap" do
    InstanceVersion.create!(hostname: "mac-worker", role: "worker", version: "x",
                            started_at: 1.hour.ago, last_heartbeat_at: 4.minutes.ago)
    allow(WorkerStorageIdentity).to receive(:queue_key).and_return("storage-linux")
    allow(InstanceVersion).to receive(:worker_queue_live?).and_call_original
    allow(InstanceVersion).to receive(:worker_queue_live?).with("resume-storage-mac").and_return(false)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago, worker_hostname: "mac-worker", worker_storage_key: "storage-mac")
    step.update_columns(state: "running", started_at: 10.minutes.ago)
    run.update_columns(state: "running", started_at: 10.minutes.ago, last_heartbeat_at: 4.minutes.ago)
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(false)

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :workspace_missing)).to be_nil
    expect(plan(result, :recover_missing_workspace)).to be_nil
  end

  it "classifies resumable agent sessions present and missing" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_step.update_columns(state: "failed", finished_at: Time.current)
    present = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "failed",
      agent_outcome: "worker_died",
      finished_at: Time.current
    )
    ProviderSession.create!(resumable: present, provider: "claude", session_id: "session-1", transcript_jsonl: "{}\n")
    missing_step = workflow.steps.create!(kind: "respond", position: agent_step.position + 1, state: "failed", finished_at: Time.current)
    missing = missing_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "failed",
      agent_outcome: "worker_died",
      live_session_id: "session-2",
      finished_at: Time.current
    )

    result = reconcile(workflow_id: workflow.id)

    present_issue = kind(result, :resumable_agent_session_present)
    missing_issue = kind(result, :resumable_agent_session_missing)
    expect(present_issue.affected_ids[:run_ids]).to include(present.id)
    expect(present_issue.safe_to_auto_repair).to eq(true)
    expect(missing_issue.affected_ids[:run_ids]).to include(missing.id)
    expect(missing_issue.safe_to_auto_repair).to eq(false)
    expect(plan(result, :resume_failed_step)).to have_attributes(auto_executable: true, target_id: present.id)
  end

  # Same loop as the retry planner's (F44): AutoRetryJob skips a resume whose
  # Run's workspace the branch has moved past, budget-exempt, and requests a
  # reconciliation; this planner did not check it either.
  it "does not keep planning resumes from a Run whose branch was rewritten" do
    job.update_columns(state: "failed", pr_number: 77, branch_name: "syrus/issue-42-#{job.id}")
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago)
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_step.update_columns(state: "failed", finished_at: 10.minutes.ago)
    failed = agent_step.runs.create!(
      job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude", state: "failed",
      agent_outcome: "worker_died", head_sha: "a" * 40, finished_at: 10.minutes.ago
    )
    ProviderSession.create!(resumable: failed, provider: "claude", session_id: "session-rewritten", transcript_jsonl: "{}\n")
    job.update_columns(mergeability_head_sha: "b" * 40, mergeability_checked_at: 1.minute.ago)

    3.times do
      reconcile_and_execute(workflow_id: workflow.id)
      AutoRetryAttempt.pending.update_all(scheduled_at: 1.minute.ago)
      AutoRetryAttempt.pending.each { |attempt| AutoRetryJob.perform_now(attempt.id) }
    end

    expect(AutoRetryAttempt.where(run: failed).count).to be <= 1
  end

  it "ignores stale failed resumable runs after a newer run owns the step" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    failed = agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "failed",
      agent_outcome: "worker_died",
      created_at: 10.minutes.ago,
      finished_at: 9.minutes.ago
    )
    ProviderSession.create!(resumable: failed, provider: "claude", session_id: "session-stale", transcript_jsonl: "{}\n")
    agent_step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "claude",
      state: "queued",
      created_at: 1.minute.ago
    )
    agent_step.update_columns(state: "queued", finished_at: nil)
    workflow.update_columns(state: "running", finished_at: nil)

    result = reconcile(run_id: failed.id)

    expect(kind(result, :resumable_agent_session_present)).to be_nil
    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :resume_failed_step)).to be_nil
    expect(plan(result, :retry_failed_step)).to be_nil
  end

  it "ignores generic failed-run repairs on superseded non-latest workflows" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    workflow.update_columns(state: "failed", finished_at: 20.minutes.ago)
    agent_step.update_columns(state: "failed", finished_at: 20.minutes.ago)
    run.update_columns(
      state: "failed",
      agent_outcome: "worker_died",
      finished_at: 20.minutes.ago
    )
    run.create_run_failure_classification!(
      classification: "worker_died",
      retryable: true,
      confidence: 0.95,
      reason: "worker died",
      classified_at: 20.minutes.ago
    )
    newer = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      state: "failed",
      created_at: 10.minutes.ago,
      finished_at: 5.minutes.ago
    )
    newer.steps.create!(kind: "pr_open", position: 0, state: "failed", finished_at: 5.minutes.ago)

    result = reconcile(job_id: job.id)

    expect(job.latest_workflow).to eq(newer)
    expect(kind(result, :resumable_agent_session_missing)).to be_nil
    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :retry_workflow)).to be_nil
  end

  # Every retry action this issue can plan refuses a Workflow that is still
  # queued or running (step retry and rebuild need it failed; resume refuses
  # active runtime work; whole-Workflow retry needs it finished). Flagging a
  # failed grader inside a running merge-train grade loop only produced a
  # refused repair on every pass until the loop finished.
  it "does not plan a retry for a failed Run while its Workflow is still running" do
    run.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "running", started_at: 10.minutes.ago, finished_at: nil)
    RunFailureClassification.create!(
      run: run,
      classification: "grader_failure",
      retryable: true,
      confidence: 0.9,
      reason: "grader failed inside a running grade loop",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
  end

  # Every retry this issue can plan is refused while the Workflow has a
  # pending attempt (RepairExecutor#auto_retry_blocker_for), so planning one
  # each pass until the attempt fires was a refused plan every minute ("retry
  # already pending"). A pending attempt now always has a job that runs it or
  # is skipped (F171), so the classifier waits for it.
  it "does not plan a retry while the Workflow already has one pending" do
    run.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run, classification: "rate_limited", retryable: true, confidence: 0.9,
      reason: "GitHub API rate limited", classified_at: Time.current
    )
    AutoRetryAttempt.create!(
      job: job, workflow: workflow, run: run, agent_provider: "claude",
      failure_classification: "rate_limited", retry_kind: "failed_step",
      attempt_number: 1, scheduled_at: 10.minutes.from_now
    )

    expect(kind(reconcile(run_id: run.id), :retryable_run_failure)).to be_nil
  end

  it "plans retryable rate-limit failures for the reset time instead of immediate retry" do
    reset_at = 12.minutes.from_now
    job.user.update!(gh_rate_limit_reset_at: reset_at)
    run.update_columns(state: "failed", finished_at: Time.current)
    step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "rate_limited",
      retryable: true,
      confidence: 0.9,
      reason: "GitHub API rate limited",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)
    issue = kind(result, :retryable_run_failure)
    repair_plan = result.repair_plans.find { |candidate| candidate.action == "schedule_retry_after_rate_limit" && candidate.target_id == run.id }

    expect(issue.retry_after.to_i).to eq(reset_at.to_i)
    expect(repair_plan.auto_executable).to eq(true)
    expect(repair_plan.retry_after.to_i).to eq(reset_at.to_i)
  end

  it "plans retryable rate-limit failures for provider-reported reset text instead of fixed backoff" do
    now = Time.zone.parse("2026-09-18 06:14:12 UTC")
    reset_at = Time.zone.parse("2026-09-18 06:45:00 UTC")
    run.update_columns(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: "rate_limit",
      finished_at: now
    )
    step.update_columns(state: "failed", finished_at: now)
    workflow.update_columns(state: "failed", finished_at: now)
    run.update_columns(artifacts: run.artifacts.to_h.merge(ProviderQuotaReset::ARTIFACT_KEY => "2026-09-18T06:40:00Z"))
    replace_failure_classification!(
      run,
      classification: "rate_limited",
      retryable: true,
      confidence: 0.9,
      reason: "The run hit an external rate limit.",
      classified_at: now
    )

    result = reconcile(run_id: run.id, now: now)
    issue = kind(result, :retryable_run_failure)
    repair_plan = plan(result, :schedule_retry_after_rate_limit)

    expect(issue.retry_after.to_i).to eq(reset_at.to_i)
    expect(repair_plan).to have_attributes(auto_executable: true, target_id: run.id)
    expect(repair_plan.retry_after.to_i).to eq(reset_at.to_i)
    expect(repair_plan.retry_after).to be > now + AutoRetryAttempt::BACKOFFS.first
  end

  # An active train whose workflow failed has no runtime, and reaping it is the
  # right answer -- unless a relaunch is already on its way. These three cases
  # are what tell those apart.
  describe "a stale active merge train" do
    def stale_train!(workflow_state: "failed")
      train = MergeTrain.create!(
        repository: job.repository, base_branch: job.repository.default_branch,
        state: "grading", priority: "medium"
      )
      MergeTrainMember.create!(merge_train: train, job: job, position: 0)
      job.update_columns(state: "landing")
      update_columns_with_artifacts(workflow, trigger_kind: "merge_train",
        state: workflow_state,
        finished_at: (Time.current if workflow_state == "failed"),
        artifacts: { "merge_train_id" => train.id }
      )
      step.update_columns(kind: "merge_train_assemble", state: "failed", finished_at: Time.current)
      run.update_columns(state: "failed", agent_provider: "claude", finished_at: Time.current)
      train.update_columns(updated_at: 5.minutes.ago)
      train
    end

    it "is flagged when nothing owns it" do
      stale_train!

      expect(kind(reconcile(job_id: job.id), :stale_active_merge_train_without_runtime)).to be_present
    end

    # MergeTrainFailureHandler preserves an assembly it expects to reuse and
    # schedules the relaunch itself. Reaping the train in the window before that
    # attempt fires discards both the assembly and the real failure reason, and
    # replaces it with "no active Workflow or WorkUnit owns it".
    it "is left alone while its preserved relaunch is still pending" do
      stale_train!
      AutoRetryAttempt.create!(
        job: job, workflow: workflow, run: run, agent_provider: "claude",
        failure_classification: "application_error",
        retry_kind: AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND,
        attempt_number: 1, scheduled_at: 30.seconds.from_now
      )

      expect(kind(reconcile(job_id: job.id), :stale_active_merge_train_without_runtime)).to be_nil
    end

    # Bounded on purpose: an attempt whose worker died never performs, and one
    # parked hours out behind a provider backoff would hold the landing lock
    # for those hours.
    it "is flagged again once a pending relaunch is overdue past the grace" do
      stale_train!
      AutoRetryAttempt.create!(
        job: job, workflow: workflow, run: run, agent_provider: "claude",
        failure_classification: "application_error",
        retry_kind: AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND,
        attempt_number: 1,
        scheduled_at: (described_class::PRESERVED_MERGE_TRAIN_RELAUNCH_GRACE + 1.minute).ago
      )

      expect(kind(reconcile(job_id: job.id), :stale_active_merge_train_without_runtime)).to be_present
    end

    # A merge-train workflow waiting on admission -- no capable worker, main
    # branch health -- still owns its train. `blocked` was missing from the
    # active states, so the train was reaped out from under an assembly that
    # was about to start.
    it "is left alone while its workflow is blocked waiting for admission" do
      stale_train!(workflow_state: "blocked")

      expect(kind(reconcile(job_id: job.id), :stale_active_merge_train_without_runtime)).to be_nil
    end

    # The repair's re-check counted only queued and running Workflows and
    # ignored a pending relaunch, so an owner that appeared between planning
    # and execution did not stop it (MergeTrainOwnership is now shared).
    it "is not failed by an already-planned repair once a relaunch is pending" do
      train = stale_train!
      result = reconcile(job_id: job.id)
      expect(plan(result, :fail_stale_active_merge_train)).to be_present
      AutoRetryAttempt.create!(
        job: job, workflow: workflow, run: run, agent_provider: "claude",
        failure_classification: "application_error",
        retry_kind: AutoRetryAttempt::PRESERVED_MERGE_TRAIN_RETRY_KIND,
        attempt_number: 1, scheduled_at: 30.seconds.from_now
      )

      executions = WorkEngine::RepairExecutor.call(result: result)

      expect(executions.find { |execution| execution.action == "fail_stale_active_merge_train" }.status).to eq("skipped")
      expect(train.reload.state).to eq("grading")
    end
  end

  it "keeps one delayed retry for repeated rate-limited landing reconciler passes" do
    reset_at = 12.minutes.from_now
    job.user.update!(gh_rate_limit_reset_at: reset_at)
    train = MergeTrain.create!(repository: job.repository, base_branch: job.repository.default_branch, priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: job, position: 0)
    job.update_columns(state: "landing")
    update_columns_with_artifacts(workflow, trigger_kind: "merge_train",
      state: "failed",
      finished_at: Time.current,
      artifacts: { "merge_train_id" => train.id }
    )
    step.update_columns(kind: "merge_train_land", state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", agent_provider: "claude", finished_at: Time.current)
    attach_work_unit(workflow, kind: "merge_train", state: "failed", member_jobs: [ job ])
    RunFailureClassification.create!(
      run: run,
      classification: "rate_limited",
      retryable: true,
      confidence: 0.9,
      reason: "GitHub API rate limited",
      classified_at: Time.current
    )

    expect {
      3.times { reconcile_and_execute(run_id: run.id) }
    }.to change { AutoRetryAttempt.where(workflow: workflow, run: run, failure_classification: "rate_limited").count }.by(1)
      .and have_enqueued_job(AutoRetryJob).exactly(:once)

    attempt = AutoRetryAttempt.find_by!(workflow: workflow, run: run, failure_classification: "rate_limited")
    expect(attempt).to have_attributes(retry_kind: "failed_step", performed_at: nil, skipped_reason: nil)
    expect(attempt.scheduled_at.to_i).to eq(reset_at.to_i)

    expect {
      perform_enqueued_jobs(only: AutoRetryJob)
    }.to have_enqueued_job(AutoRetryJob).with(attempt.id)

    expect(attempt.reload).to have_attributes(performed_at: nil, skipped_reason: nil)

    expect {
      3.times { reconcile_and_execute(run_id: run.id) }
    }.not_to change { AutoRetryAttempt.where(workflow: workflow, run: run, failure_classification: "rate_limited").count }
    expect(AutoRetryAttempt.pending.where(workflow: workflow, run: run, failure_classification: "rate_limited").count).to eq(1)
  end

  it "refreshes stale provider-delay classifications before planning retry loops" do
    run.update_columns(state: "failed", finished_at: Time.current, agent_outcome: nil)
    step.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    RunDiagnostic.create!(
      run: run,
      error_class: "GitRunner::GitError",
      error_message: "fatal: ambiguous argument 'HEAD': unknown revision or path not in the working tree."
    )
    replace_failure_classification!(
      run,
      classification: "rate_limited",
      retryable: true,
      confidence: 0.9,
      reason: "stale deployed classifier result",
      classified_at: 20.minutes.ago
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :schedule_retry_after_rate_limit)).to be_nil
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_present
    expect(run.run_failure_classification.reload).to have_attributes(
      classification: "git_failure",
      retryable: false
    )
  end

  # Regression: a grader loop's failed first iteration was followed by a passing
  # one and the chain moved on; between two later Steps the reconciler saw "a
  # failed Step and nothing live" and planned to continue the loop from that
  # old failure.
  it "does not treat a failed loop iteration a later one superseded as orphaned" do
    workflow.update_columns(state: "running", started_at: 60.minutes.ago)
    step.update_columns(kind: "grader_collect", loop_id: "grade", iteration: 1, position: 10,
                        state: "failed", finished_at: 30.minutes.ago)
    run.update_columns(state: "failed", finished_at: 30.minutes.ago)
    later = workflow.steps.create!(kind: "grader_collect", loop_id: "grade", iteration: 2, position: 20,
                                   state: "succeeded", finished_at: 10.minutes.ago)
    later.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider,
                       state: "succeeded", finished_at: 10.minutes.ago)
    workflow.steps.create!(kind: "summarize", position: 30, state: "queued")

    result = reconcile(workflow_id: workflow.id)

    expect(kind(result, :running_workflow_with_failed_step)).to be_nil
  end

  # Regression: two merge trains landed and succeeded while failed grader
  # Steps from an earlier grade round were still on them. The reconciler
  # planned rebuild_merge_train for those Runs on every pass -- 115 skips
  # ("Workflow is not in a failed state") in 13 hours. Nothing is left to
  # retry once the Workflow has succeeded.
  it "does not plan a retry for a failed Run on a succeeded Workflow" do
    workflow.update_columns(state: "succeeded", started_at: 60.minutes.ago, finished_at: 5.minutes.ago)
    step.update_columns(kind: "grader", state: "failed", finished_at: 40.minutes.ago)
    run.update_columns(state: "failed", finished_at: 40.minutes.ago)
    RunFailureClassification.create!(
      run: run, classification: "git_transport_transient", retryable: true,
      confidence: 0.95, reason: "early EOF", classified_at: 40.minutes.ago
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
  end

  it "ignores retryable failed Runs that were superseded by a later successful Run on the same Step" do
    step.update_columns(state: "succeeded", finished_at: 2.minutes.ago)
    workflow.update_columns(state: "running", started_at: 30.minutes.ago)
    run.update_columns(state: "failed", finished_at: 20.minutes.ago, agent_outcome: "mcp_sidecar_failed")
    RunFailureClassification.create!(
      run: run,
      classification: "mcp_sidecar_failure",
      retryable: true,
      confidence: 0.9,
      reason: "sidecar terminated",
      classified_at: 20.minutes.ago
    )
    step.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "succeeded",
      finished_at: 2.minutes.ago
    )

    result = reconcile(run_id: run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :resume_failed_step)).to be_nil
    expect(plan(result, :retry_failed_step)).to be_nil
  end

  it "recovers from a retryable failure hidden by a terminal-cleanup-cancelled replacement Run" do
    failed_at = 5.minutes.ago
    step.update_columns(kind: "adversarial_review", state: "failed", finished_at: failed_at)
    workflow.update_columns(state: "failed", finished_at: 3.minutes.ago, cleaned_up_at: nil)
    job.update_columns(state: "failed")
    run.update_columns(
      state: "failed",
      agent_provider: "codex",
      agent_outcome: "turn_failed",
      finished_at: failed_at,
      created_at: failed_at
    )
    RunDiagnostic.create!(
      run: run,
      error_class: "Steps::Base::StepFailed",
      error_message: "Selected model is at capacity. Please try a different model."
    )
    replacement = step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "codex",
      state: "queued",
      created_at: 4.minutes.ago
    )

    # The first pass plans and schedules the retry; the second waits for that
    # pending attempt instead of planning a refused one (F171).
    results = []
    expect {
      2.times { results << reconcile_and_execute(run_id: replacement.id) }
    }.to change { AutoRetryAttempt.where(run: run).count }.by(1)
      .and have_enqueued_job(AutoRetryJob).exactly(:once)
    result = results.first

    expect(kind(results.last, :retryable_run_failure)).to be_nil
    expect(kind(result, :retryable_run_failure)).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "plan_retry"
    )
    expect(result.repair_plans).to include(have_attributes(target_id: workflow.id, auto_executable: true))
    expect(run.reload.run_failure_classification).to have_attributes(
      classification: "provider_transient",
      retryable: true
    )
    expect(replacement.reload).to be_cancelled
    expect(StateTransition.for_subject(replacement).recent.first).to have_attributes(
      source: "reconciler",
      to_state: "cancelled",
      metadata: include(
        "reason_key" => "cancel_terminal_workflow_active_descendants",
        "repair_action" => "cancel_terminal_workflow_active_descendants"
      )
    )
  end

  it "keeps a deliberate replacement cancellation authoritative over an older retryable failure" do
    step.update_columns(kind: "adversarial_review", state: "failed", finished_at: 5.minutes.ago)
    workflow.update_columns(state: "failed", finished_at: 3.minutes.ago)
    run.update_columns(state: "failed", agent_outcome: "turn_failed", finished_at: 5.minutes.ago, created_at: 5.minutes.ago)
    RunFailureClassification.create!(
      run: run,
      classification: "provider_transient",
      retryable: true,
      confidence: 0.9,
      reason: "provider capacity",
      classified_at: 5.minutes.ago
    )
    replacement = step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      agent_provider: "codex",
      state: "cancelled",
      finished_at: 2.minutes.ago,
      created_at: 4.minutes.ago
    )
    StateTransition.create!(
      subject: replacement,
      from_state: "queued",
      to_state: "cancelled",
      event_name: "cancel",
      source: "operator",
      metadata: { "reason_key" => "operator_cancelled" }
    )

    result = reconcile(run_id: replacement.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(result.repair_plans.map(&:action)).not_to include("retry_workflow", "retry_failed_step", "resume_failed_step")
  end

  # Regression: a failed retry Workflow whose own retry had already run (a
  # newer retry Workflow was working on the Job) still read as a repair
  # failure needing validation, so every reconcile pass planned a retry for it
  # and the executor skipped it as "already scheduled for this Run" -- about
  # nine hundred futile repairs over one production night.
  describe "a failed repair workflow whose retry has already been performed" do
    let(:failed_attempt) do
      workflow.update_columns(state: "failed", finished_at: 1.hour.ago)
      failed_workflow_attempt_with_diagnostic(
        job: job,
        finished_at: 10.minutes.ago,
        step_kind: "adversarial_review",
        error_class: "Steps::Base::StepFailed",
        error_message: "Selected model is at capacity. Please try a different model."
      )
    end
    let(:failed_retry) { failed_attempt.first }
    let(:failed_retry_run) { failed_attempt.last }

    before do
      replace_failure_classification!(
        failed_retry_run,
        classification: "provider_transient",
        retryable: true,
        confidence: 0.9,
        reason: "provider capacity",
        classified_at: 10.minutes.ago
      )
      newer = Workflow.create!(
        job: job,
        trigger_kind: "retry",
        agent_provider: job.agent_provider,
        state: "running",
        started_at: 5.minutes.ago,
        chain_template: []
      )
      newer.steps.create!(kind: "prepare", position: 0, state: "running")
      job.update_columns(state: "running")
    end

    it "is still planned while no retry was scheduled for the Run and only unrelated work followed it" do
      job.workflows.where(trigger_kind: "retry", state: "running").update_all(trigger_kind: "rebase")

      result = reconcile(job_id: job.id)

      expect(kind(result, :retryable_run_failure)).to be_present
    end

    # A newer whole-Job attempt replaced the failed retry, so its failure is
    # history even though no retry was ever scheduled for its Run.
    it "is not planned once a newer whole-Job attempt replaced it" do
      result = reconcile(job_id: job.id)

      expect(kind(result, :retryable_run_failure)).to be_nil
    end

    it "is not planned again once that retry has run" do
      AutoRetryAttempt.create!(
        job: job,
        workflow: failed_retry,
        run: failed_retry_run,
        agent_provider: "claude",
        failure_classification: "provider_transient",
        retry_kind: "retry_workflow",
        attempt_number: 1,
        scheduled_at: 6.minutes.ago,
        performed_at: 5.minutes.ago
      )

      result = reconcile(job_id: job.id)

      expect(kind(result, :retryable_run_failure)).to be_nil
    end
  end

  it "plans provider usage-limit failures for the provider reset time" do
    run.update_columns(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: "provider_usage_limit",
      finished_at: Time.zone.parse("2026-08-01 08:30:00 UTC")
    )
    step.update_columns(state: "failed", finished_at: run.finished_at)
    workflow.update_columns(state: "failed", finished_at: run.finished_at)
    run.update_columns(artifacts: run.artifacts.to_h.merge(ProviderQuotaReset::ARTIFACT_KEY => Time.find_zone("America/New_York").parse("2026-08-01 07:00:00").iso8601))
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      retryable: false,
      confidence: 0.95,
      reason: "provider usage exhausted",
      classified_at: run.finished_at
    )

    result = reconcile(run_id: run.id, now: Time.zone.parse("2026-08-01 10:00:00 UTC"))
    issue = kind(result, :retryable_run_failure)
    repair_plan = result.repair_plans.find { |candidate| candidate.action == "schedule_retry_after_rate_limit" && candidate.target_id == run.id }

    expect(issue.retry_after).to eq(Time.find_zone("America/New_York").parse("2026-08-01 07:05:00"))
    expect(repair_plan).to have_attributes(auto_executable: true, target_id: run.id)
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
  end

  it "plans deterministic idempotent failed steps for in-place retry" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :retry_failed_step)

    expect(repair_plan).to have_attributes(auto_executable: true, target_type: "Workflow", target_id: workflow.id)
    expect(repair_plan.preconditions["step_repair_semantics"]).to eq("deterministic_idempotent")
  end

  it "keeps failed ci_failure validation visible after an unrelated successful rebase" do
    AppSetting.current.update!(workflow_admission_control_enabled: false)

    %w[prepare grader_fanout].each do |failed_step_kind|
      target_job = Factories.job(agent_provider: "claude")
      initial = target_job.latest_workflow
      initial_step = initial.first_step
      initial_run = initial_step.runs.first
      initial.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
      initial_step.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
      initial_run.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
      target_job.update_columns(state: "failed")

      ci_workflow = Workflow.create!(
        job: target_job,
        trigger_kind: "ci_failure",
        agent_provider: target_job.agent_provider,
        state: "failed",
        started_at: 15.minutes.ago,
        finished_at: 14.minutes.ago,
        cleaned_up_at: nil
      )
      ci_step = ci_workflow.steps.create!(
        kind: failed_step_kind,
        position: 0,
        state: "failed",
        started_at: 15.minutes.ago,
        finished_at: 14.minutes.ago
      )
      ci_run = ci_step.runs.create!(
        job: target_job,
        trigger_kind: "ci_failure",
        agent_provider: target_job.agent_provider,
        state: "failed",
        started_at: 15.minutes.ago,
        finished_at: 14.minutes.ago
      )
      RunDiagnostic.create!(
        run: ci_run,
        error_class: "ActiveRecord::ConnectionNotEstablished",
        error_message: "Can't connect to server on syrus-mysql (115)"
      )
      attach_work_unit(ci_workflow, kind: "ci_failure", state: "failed")

      rebase = Workflow.create!(
        job: target_job,
        trigger_kind: "rebase",
        agent_provider: target_job.agent_provider,
        state: "succeeded",
        started_at: 10.minutes.ago,
        finished_at: 9.minutes.ago
      )
      rebase_step = rebase.steps.create!(
        kind: "force_push",
        position: 0,
        state: "succeeded",
        finished_at: 9.minutes.ago
      )
      rebase_step.runs.create!(
        job: target_job,
        trigger_kind: "rebase",
        agent_provider: target_job.agent_provider,
        state: "succeeded",
        finished_at: 9.minutes.ago
      )
      attach_work_unit(rebase, kind: "rebase", state: "succeeded")

      result = nil
      expect {
        result = reconcile_and_execute(job_id: target_job.id)
      }.to change { AutoRetryAttempt.where(retry_kind: "failed_step").count }.by(1)
        .and have_enqueued_job(AutoRetryJob)
      attempt = AutoRetryAttempt.order(:id).last

      expect(kind(result, :retryable_run_failure)).to have_attributes(
        safe_to_auto_repair: true,
        recommended_repair_action: "plan_retry"
      )
      expect(plan(result, :retry_failed_step)).to have_attributes(
        auto_executable: true,
        target_type: "Workflow",
        target_id: ci_workflow.id
      )
      expect(ci_run.reload.run_failure_classification).to have_attributes(
        classification: "database_lock",
        retryable: true
      )

      expect {
        perform_enqueued_jobs(only: AutoRetryJob)
      }.to change { target_job.workflows.count }.by(1)
      expect(attempt.reload).to have_attributes(performed_at: be_present, skipped_reason: nil)
      expect(target_job.workflows.order(:id).last).to have_attributes(trigger_kind: "retry")
    end
  end

  it "does not retry an older ci_failure after newer successful validation" do
    workflow.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
    step.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
    run.update_columns(state: "succeeded", started_at: 20.minutes.ago, finished_at: 19.minutes.ago)
    job.update_columns(state: "failed")

    ci_workflow = Workflow.create!(
      job: job,
      trigger_kind: "ci_failure",
      agent_provider: job.agent_provider,
      state: "failed",
      finished_at: 14.minutes.ago,
      cleaned_up_at: nil
    )
    ci_step = ci_workflow.steps.create!(
      kind: "grader_fanout",
      position: 0,
      state: "failed",
      finished_at: 14.minutes.ago
    )
    ci_run = ci_step.runs.create!(
      job: job,
      trigger_kind: "ci_failure",
      agent_provider: job.agent_provider,
      state: "failed",
      finished_at: 14.minutes.ago
    )
    RunFailureClassification.create!(
      run: ci_run,
      classification: "database_lock",
      retryable: true,
      confidence: 0.8,
      reason: "transient DB connection failure",
      classified_at: 14.minutes.ago
    )

    validated = Workflow.create!(
      job: job,
      trigger_kind: "retry",
      agent_provider: job.agent_provider,
      state: "succeeded",
      finished_at: 9.minutes.ago
    )
    validated.steps.create!(kind: "grader_collect", position: 0, state: "succeeded", finished_at: 9.minutes.ago)

    result = reconcile(job_id: job.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :retry_workflow)).to be_nil
  end

  # Regression: an older retry failed on a lost database connection; a newer
  # retry graded and then failed at pr_open waiting for a stable stack base;
  # its checkpoint resume (prepare + pr_open, no grader) implemented the Job.
  # The resume is not a validating Workflow, so the older retry's failure was
  # still "awaiting validation" and was planned the moment the resume
  # finished: the retry_workflow re-implemented an implemented Job.
  it "does not plan a retry for an older retry once a newer whole-Job attempt replaced it" do
    workflow.update_columns(state: "failed", trigger_kind: "retry", started_at: 3.hours.ago, finished_at: 2.hours.ago, cleaned_up_at: nil)
    step.update_columns(kind: "format", state: "failed", finished_at: 2.hours.ago)
    run.update_columns(state: "failed", trigger_kind: "retry", agent_provider: job.agent_provider, finished_at: 2.hours.ago)
    RunFailureClassification.create!(
      run: run, classification: "worker_died", retryable: true, confidence: 0.9,
      reason: "lost database connection", classified_at: 2.hours.ago
    )
    newer = Workflow.create!(
      job: job, trigger_kind: "retry", agent_provider: job.agent_provider, state: "failed",
      created_at: 90.minutes.ago, finished_at: 10.minutes.ago
    )
    newer.steps.create!(kind: "grader_collect", position: 0, state: "succeeded", finished_at: 30.minutes.ago)
    pr_open = newer.steps.create!(kind: "pr_open", position: 1, state: "failed", finished_at: 10.minutes.ago)
    pr_open_run = pr_open.runs.create!(job: job, trigger_kind: "retry", agent_provider: job.agent_provider, state: "failed", finished_at: 10.minutes.ago)
    resume = Workflow.create!(
      job: job, trigger_kind: "retry", agent_provider: job.agent_provider, state: "succeeded",
      created_at: 8.minutes.ago, finished_at: 2.minutes.ago,
      artifacts: { "auto_retry_attempt_id" => AutoRetryAttempt.create!(
        job: job, workflow: newer, run: pr_open_run, agent_provider: job.agent_provider,
        failure_classification: "awaiting_stable_base", retry_kind: "retry_workflow",
        attempt_number: 1, scheduled_at: 9.minutes.ago, performed_at: 8.minutes.ago
      ).id }
    )
    resume.steps.create!(kind: "prepare", position: 0, state: "succeeded", finished_at: 6.minutes.ago)
    resume.steps.create!(kind: "pr_open", position: 1, state: "succeeded", finished_at: 2.minutes.ago)
    job.update_columns(state: "implemented")

    result = nil
    expect { result = reconcile_and_execute(job_id: job.id) }.not_to change(AutoRetryAttempt, :count)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :retry_workflow)).to be_nil
  end

  it "does not plan automatic repair for external_pr_ingest grader failures even when the classification looks retryable" do
    external_job = Job.create!(
      user: job.user, repository: job.repository,
      kind: "external_pr", state: "implemented",
      external_pr_number: 91, branch_name: "dependabot/bundler/sqlite3-2.9.4"
    )
    ingest_workflow = Workflow.create!(job: external_job, trigger_kind: "external_pr_ingest", state: "failed", finished_at: Time.current)
    grader_step = ingest_workflow.steps.create!(kind: "grader", position: 0, state: "failed", finished_at: Time.current)
    grader_run = grader_step.runs.create!(job: external_job, trigger_kind: "external_pr_ingest", agent_provider: "claude", state: "failed", finished_at: Time.current)
    external_job.update_columns(state: "failed")
    RunFailureClassification.create!(
      run: grader_run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(ingest_workflow)).and_return(true)

    result = reconcile(run_id: grader_run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
    expect(plan(result, :retry_failed_step)).to be_nil
  end

  it "refreshes missing classifications so provider server errors can auto-retry" do
    step.update_columns(kind: "implement", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", agent_outcome: "server_error", agent_provider: "claude", finished_at: Time.current)

    result = reconcile(run_id: run.id)
    issue = kind(result, :retryable_run_failure)

    expect(issue).to be_present
    expect(issue.evidence).to include(
      "classification" => "provider_transient",
      "retryable" => true
    )
    expect(run.reload.run_failure_classification).to have_attributes(
      classification: "provider_transient",
      retryable: true
    )
  end

  it "executes safe retry plans through AutoRetryAttempt and AutoRetryJob" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    unit = attach_work_unit(workflow, state: "failed")
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.to change { AutoRetryAttempt.where(retry_kind: "failed_step").count }.by(1)
      .and have_enqueued_job(AutoRetryJob)

    attempt = AutoRetryAttempt.last
    expect(attempt).to have_attributes(workflow: workflow, run: run, failure_classification: "timeout")
    expect(unit.reload).to have_attributes(state: "blocked", blocked_reason: "auto_retry_backoff")
    expect(unit.blocked_details).to include("auto_retry_attempt_id" => attempt.id)
    expect(result.repair_executions).to include(repair_execution(:retry_failed_step, workflow))
  end

  it "schedules one delayed bounded retry for a transient prepare Git transport failure" do
    now = Time.zone.parse("2026-11-17 12:00:00 UTC")
    travel_to(now) do
      step.update_columns(kind: "prepare", state: "failed", finished_at: now)
      workflow.update_columns(state: "failed", finished_at: now, cleaned_up_at: nil)
      run.update_columns(state: "failed", finished_at: now)
      unit = attach_work_unit(workflow, state: "failed")
      RunDiagnostic.create!(
        run: run,
        error_class: "GitRunner::GitError",
        error_message: "git ls-remote --heads https://github.com/owner/repo.git refs/heads/topic exited 128\n" \
          "fatal: Failed to connect to github.com port 443: Could not connect to server",
        problem_code: "git_transport_transient"
      )

      expect {
        reconcile_and_execute(run_id: run.id)
      }.to change { AutoRetryAttempt.where(run: run, failure_classification: "git_transport_transient").count }.by(1)
        .and have_enqueued_job(AutoRetryJob).exactly(:once)

      attempt = AutoRetryAttempt.find_by!(run: run, failure_classification: "git_transport_transient")
      expect(attempt).to have_attributes(
        retry_kind: "failed_step",
        attempt_number: 1,
        scheduled_at: now + AutoRetryAttempt::BACKOFFS.first,
        performed_at: nil,
        skipped_reason: nil
      )
      expect(unit.reload).to have_attributes(state: "blocked", blocked_reason: "auto_retry_backoff")
      expect(run.reload.run_failure_classification).to have_attributes(
        classification: "git_transport_transient",
        retryable: true
      )

      expect {
        reconcile_and_execute(run_id: run.id)
      }.not_to change { AutoRetryAttempt.where(run: run, failure_classification: "git_transport_transient").count }
    end
  end

  it "opens a repeated-failure circuit instead of rebuilding a merge train after identical diagnostics recur" do
    now = Time.zone.parse("2026-09-21 12:18:00 UTC")
    train = MergeTrain.create!(repository: job.repository, base_branch: job.repository.default_branch, priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: job, position: 0)
    job.update_columns(state: "landing")
    workflow.update_columns(state: "succeeded", finished_at: now - 30.minutes)
    step.update_columns(state: "succeeded", finished_at: now - 30.minutes)
    run.update_columns(state: "succeeded", finished_at: now - 30.minutes)

    # One attempt per THRESHOLD, derived from the constant so this cannot drift
    # from it the way a hardcoded count did.
    latest_workflow = _latest_step = latest_run = nil
    WorkEngine::RepeatedFailureCircuit::THRESHOLD.times do |index|
      minutes_ago = (WorkEngine::RepeatedFailureCircuit::THRESHOLD - 1 - index) * 10
      latest_workflow, _latest_step, latest_run =
        failed_workflow_attempt_with_diagnostic(job: job, trigger_kind: "merge_train", finished_at: now - minutes_ago.minutes)
    end
    latest_workflow.update!(artifacts: { "merge_train_id" => train.id })
    attach_work_unit(latest_workflow, kind: "merge_train", state: "failed", member_jobs: [ job ])
    latest_run.run_failure_classification.update!(
      classification: "application_error",
      retryable: false,
      confidence: 0.9,
      reason: "application exception",
      classified_at: now
    )

    result = reconcile(run_id: latest_run.id, now: now)
    issue = kind(result, :repeated_failure_circuit_open)

    expect(issue).to have_attributes(
      severity: "error",
      safe_to_auto_repair: false,
      recommended_repair_action: "operator_review_repeated_failure_circuit"
    )
    expect(issue.evidence).to include(
      "streak_count" => WorkEngine::RepeatedFailureCircuit::THRESHOLD,
      "threshold" => WorkEngine::RepeatedFailureCircuit::THRESHOLD,
      "app_revision" => "pre-fix-sha",
      "error_class" => "NoMethodError"
    )
    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(plan(result, :rebuild_merge_train)).to be_nil
    expect(plan(result, :operator_review_repeated_failure_circuit)).to have_attributes(auto_executable: false)
  end

  # A grade loop moved on past an iteration whose grader died; the loop then
  # stopped for its own reason. The retry planned for the old iteration is
  # always skipped ("source step superseded by a later loop iteration"), and
  # that skip spends budget, so planning it every pass only burned the budget.
  it "does not plan a retry for a failure in a loop iteration a later one superseded" do
    job.update_columns(state: "failed")
    workflow.steps.delete_all
    workflow.update_columns(state: "failed", started_at: 30.minutes.ago, finished_at: 5.minutes.ago)
    create = lambda do |kind, position, iteration, state|
      workflow.steps.create!(kind: kind, position: position, state: state, loop_id: "grade-loop", iteration: iteration,
                             finished_at: 10.minutes.ago)
    end
    old_grader = create.call("grader", 1, 1, "failed")
    old_run = old_grader.runs.create!(job: job, trigger_kind: workflow.trigger_kind, state: "failed", agent_outcome: "worker_died",
                                      finished_at: 20.minutes.ago)
    old_run.create_run_failure_classification!(classification: "worker_died", retryable: true, confidence: 1.0,
                                               reason: "worker restarted", classified_at: 20.minutes.ago)
    create.call("grader_fanout", 2, 2, "succeeded")
    create.call("grader", 3, 2, "failed")
    create.call("grader_collect", 4, 2, "failed")

    result = reconcile(run_id: old_run.id)

    expect(kind(result, :retryable_run_failure)).to be_nil
  end

  it "resets the repeated-failure circuit when the app revision changes" do
    now = Time.zone.parse("2026-09-21 15:13:00 UTC")
    job.update_columns(state: "failed")
    workflow.update_columns(state: "succeeded", finished_at: now - 30.minutes)
    step.update_columns(state: "succeeded", finished_at: now - 30.minutes)
    run.update_columns(state: "succeeded", finished_at: now - 30.minutes)

    failed_workflow_attempt_with_diagnostic(job: job, finished_at: now - 20.minutes, app_revision: "pre-fix-sha")
    failed_workflow_attempt_with_diagnostic(job: job, finished_at: now - 10.minutes, app_revision: "pre-fix-sha")
    latest_workflow, _latest_step, latest_run = failed_workflow_attempt_with_diagnostic(job: job, finished_at: now, app_revision: "post-fix-sha")
    latest_run.run_failure_classification.update!(
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "transient timeout",
      classified_at: now
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(latest_workflow)).and_return(true)

    result = reconcile(run_id: latest_run.id, now: now)

    expect(kind(result, :repeated_failure_circuit_open)).to be_nil
    expect(kind(result, :retryable_run_failure)).to be_present
    expect(plan(result, :retry_failed_step)).to have_attributes(auto_executable: true, target_id: latest_workflow.id)
  end

  it "schedules retryable failures with escalating backoff by attempt number" do
    now = Time.zone.parse("2026-08-01 10:00:00 UTC")

    AutoRetryAttempt::BACKOFFS.each_with_index do |backoff, prior_attempt_count|
      retry_job = Factories.job(agent_provider: "claude")
      retry_job.update!(job_provider_setting: "claude")
      retry_workflow = retry_job.latest_workflow
      retry_step = retry_workflow.first_step
      retry_run = retry_step.runs.first

      retry_step.update_columns(kind: "grader", state: "failed", finished_at: now)
      retry_workflow.update_columns(state: "failed", finished_at: now, cleaned_up_at: nil)
      retry_run.update_columns(state: "failed", finished_at: now)
      RunFailureClassification.create!(
        run: retry_run,
        classification: "timeout",
        retryable: true,
        confidence: 0.85,
        reason: "grader timed out",
        classified_at: now
      )
      prior_attempt_count.times do |index|
        prior_run = retry_step.runs.create!(
          job: retry_job,
          trigger_kind: retry_workflow.trigger_kind,
          agent_provider: retry_run.agent_provider,
          state: "failed",
          # Created before `retry_run`: the newest Run controls a failed Step.
          created_at: retry_run.created_at - (prior_attempt_count - index).hours,
          finished_at: now - 1.hour
        )
        AutoRetryAttempt.create!(
          job: retry_job,
          workflow: retry_workflow,
          run: prior_run,
          agent_provider: retry_run.agent_provider,
          failure_classification: "timeout",
          retry_kind: "failed_step",
          attempt_number: index + 1,
          scheduled_at: now - 1.hour,
          performed_at: now - 30.minutes
        )
      end
      allow(File).to receive(:directory?).and_call_original
      allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(retry_workflow)).and_return(true)

      expect {
        reconcile_and_execute(run_id: retry_run.id, now: now)
      }.to change { AutoRetryAttempt.where(job: retry_job, skipped_reason: nil).count }.by(1)
        .and have_enqueued_job(AutoRetryJob)

      attempt = AutoRetryAttempt.where(job: retry_job).order(:id).last
      expect(attempt).to have_attributes(attempt_number: prior_attempt_count + 1)
      expect(attempt.scheduled_at.to_i).to eq((now + backoff).to_i)
    end
  end

  it "does not count attempts skipped as waits against WorkEngine retry budget" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    RepairLadder.automatic_limit_for("timeout").times do
      attempt = AutoRetryAttempt.create!(
        job: job,
        workflow: workflow,
        run: run,
        agent_provider: "claude",
        failure_classification: "timeout",
        retry_kind: "failed_step",
        attempt_number: 1,
        scheduled_at: Time.current
      )
      attempt.skip!("Provider temporarily unavailable", reason_code: "claude_degraded", disposition: AutoRetryAttempt::WAIT_DISPOSITION)
    end
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    expect {
      reconcile_and_execute(run_id: run.id)
    }.to change { AutoRetryAttempt.pending.where(run: run, retry_kind: "failed_step").count }.by(1)
      .and have_enqueued_job(AutoRetryJob)

    expect(AutoRetryAttempt.pending.find_by!(run: run).attempt_number).to eq(1)
  end

  it "executes provider quota plans by creating a delayed auto-retry attempt" do
    reset_at = Time.find_zone("America/New_York").parse("2026-08-01 07:05:00")
    run.update_columns(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: "provider_usage_limit",
      finished_at: Time.zone.parse("2026-08-01 08:30:00 UTC")
    )
    step.update_columns(state: "failed", finished_at: run.finished_at)
    workflow.update_columns(state: "failed", finished_at: run.finished_at)
    run.update_columns(artifacts: run.artifacts.to_h.merge(ProviderQuotaReset::ARTIFACT_KEY => Time.find_zone("America/New_York").parse("2026-08-01 07:00:00").iso8601))
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      retryable: false,
      confidence: 0.95,
      reason: "provider usage exhausted",
      classified_at: run.finished_at
    )

    expect {
      reconcile_and_execute(run_id: run.id, now: Time.zone.parse("2026-08-01 10:00:00 UTC"))
    }.to change { AutoRetryAttempt.where(failure_classification: "provider_usage_limit").count }.by(1)
      .and have_enqueued_job(AutoRetryJob)

    attempt = AutoRetryAttempt.last
    expect(attempt).to have_attributes(workflow: workflow, run: run, retry_kind: "failed_step")
    expect(attempt.scheduled_at.to_i).to eq(reset_at.to_i)
  end

  it "executes provider quota plans with the new effective provider for default-provider jobs" do
    job.user.update_columns(agent_provider: "codex", codex_api_key: "ck-test")
    job.update!(job_provider_setting: "default")
    run.update_columns(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: "provider_usage_limit",
      finished_at: Time.zone.parse("2026-08-01 08:30:00 UTC")
    )
    step.update_columns(state: "failed", finished_at: run.finished_at)
    workflow.update_columns(state: "failed", agent_provider: "claude", finished_at: run.finished_at)
    RunDiagnostic.create!(
      run: run,
      error_class: "Steps::Base::StepFailed",
      error_message: "You're out of extra usage - resets 7am (America/New_York)"
    )
    replace_failure_classification!(
      run,
      classification: "provider_usage_limit",
      retryable: false,
      confidence: 0.95,
      reason: "provider usage exhausted",
      classified_at: run.finished_at
    )
    now = Time.zone.parse("2026-08-01 10:00:00 UTC")
    expect {
      reconcile_and_execute(run_id: run.id, now: now)
    }.to change { AutoRetryAttempt.where(failure_classification: "provider_usage_limit").count }.by(1)
      .and have_enqueued_job(AutoRetryJob)

    attempt = AutoRetryAttempt.last
    expect(attempt).to have_attributes(workflow: workflow, run: run, agent_provider: "codex", retry_kind: "failed_step")
    expect(attempt.scheduled_at.to_i).to eq(now.to_i)
  end

  it "does not execute safe retry plans while the provider circuit is open" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
    decision = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: 10.minutes.from_now,
      failure_count: 5,
      job_count: 3,
      signature: "timeout"
    )
    allow(ProviderCircuitBreaker).to receive(:call).and_call_original
    allow(ProviderCircuitBreaker).to receive(:call).with("claude", any_args).and_return(decision)
    allow(ProviderCircuitBreaker).to receive(:open_circuits).and_return([ decision ])

    result = nil
    expect {
      result = reconcile_and_execute(run_id: run.id)
    }.not_to change { AutoRetryAttempt.count }

    expect(plan(result, :retry_failed_step)).to have_attributes(auto_executable: true)
    expect(result.repair_executions).to include(repair_execution(:retry_failed_step, workflow, status: "skipped"))
  end

  it "coalesces repeated no-op retry repair audit logs for an unchanged stuck run" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)
    # The classifier waits for a pending attempt (F171), so the refused plan is
    # captured before the attempt exists and then executed repeatedly, the
    # way an executor pass that raced the scheduling one sees it.
    retry_plan = reconcile(run_id: run.id).repair_plans.find { |candidate| candidate.action == "retry_failed_step" }
    expect(retry_plan).to be_present
    AutoRetryAttempt.create!(
      job: job,
      workflow: workflow,
      run: run,
      agent_provider: run.agent_provider,
      failure_classification: "timeout",
      retry_kind: "failed_step",
      attempt_number: 1,
      scheduled_at: 1.minute.from_now
    )

    replay = Data.define(:repair_plans).new([ retry_plan ])
    3.times { WorkEngine::RepairExecutor.call(result: replay) }

    audit_chunks = JobLog.where(run: run, kind: "system").pluck(:chunk)
    expect(audit_chunks.grep(/\[work-engine reconciler\] applying retry_failed_step/).size).to eq(1)
    expect(audit_chunks.grep(/\[work-engine reconciler\] skipped retry_failed_step/).size).to eq(1)
  end

  it "does not schedule duplicate retry_workflow attempts for repeated worker_died repair ticks" do
    assert_reconcile_idempotent!(
      step_kind: "implement",
      provider: "claude",
      classification: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION,
      reason: "worker process disappeared",
      expected_action: :retry_workflow
    )
  end

  # A single still-failed Run (e.g. a visual_diff prepare/agent Run that died
  # under host IO pressure) is independently noticed by more than one issue
  # classifier: a missing resumable session proposes an immediate
  # retry_failed_step, and the worker_died failure classification separately
  # proposes the same repair with a backed-off scheduled_at. Both reach
  # schedule_auto_retry! for the exact same (workflow, run, retry_kind).
  # auto_retry_blocker_for's "pending" check only stops the second one while
  # the first attempt is still pending -- once AutoRetryJob marks it performed
  # (dispatched), a later reconciler pass over the same Run scheduled a second
  # attempt on top of it. That is the duplicate-retry burst the 2026-09-14
  # visual_diff incident batches hit under sustained worker pressure.
  it "does not schedule a duplicate worker_died retry once the first attempt has been dispatched" do
    agent_step = workflow.steps.find_by!(kind: "implement")
    agent_run = agent_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: "claude")
    failed_at = Time.current
    workflow.update_columns(state: "failed", finished_at: failed_at, cleaned_up_at: nil)
    agent_step.update_columns(state: "failed", finished_at: failed_at)
    agent_run.update_columns(
      state: "failed",
      agent_provider: "claude",
      agent_outcome: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION,
      finished_at: failed_at
    )
    RunFailureClassification.create!(
      run: agent_run,
      classification: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION,
      retryable: true,
      confidence: 0.9,
      reason: "worker process disappeared while starting the visual_diff preview",
      classified_at: failed_at
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    reconcile_and_execute(run_id: agent_run.id)

    first_attempt = AutoRetryAttempt.find_by!(
      workflow: workflow,
      run: agent_run,
      failure_classification: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION
    )
    expect(first_attempt).to have_attributes(retry_kind: "failed_step", skipped_reason: nil)

    # Simulate AutoRetryJob having dispatched the retry (performed_at set)
    # before the resulting replacement work is visible to active_runtime_work?
    first_attempt.update!(performed_at: Time.current)

    expect {
      3.times { reconcile_and_execute(run_id: agent_run.id) }
    }.not_to change {
      AutoRetryAttempt.where(workflow: workflow, run: agent_run, failure_classification: AutoRetryAttempt::WORKER_DIED_CLASSIFICATION).count
    }
  end

  # Regression: a visual review whose preview would not start failed twice
  # identically, StepDispatcher stopped rerunning it in place, and the
  # reconciler -- seeing an agentic, not "deterministic", step -- applied
  # retry_workflow, which re-implemented the whole Job from scratch to retry
  # a browser launch. A review judged nothing and changed nothing; rerunning
  # the review step is the repair.
  it "reruns a review step that could not capture evidence in place instead of retrying the workflow" do
    failed_at = Time.current
    job.update_columns(state: "running")
    workflow.update_columns(state: "failed", finished_at: failed_at, cleaned_up_at: nil)
    step.update_columns(kind: "visual_review", state: "failed", finished_at: failed_at)
    run.update_columns(state: "failed", agent_provider: "codex", finished_at: failed_at)
    RunFailureClassification.create!(
      run: run,
      classification: "review_evidence_capture_failed",
      retryable: true,
      confidence: 1.0,
      reason: "The step reported this failure as Review evidence capture failed.",
      classified_at: failed_at
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile_and_execute(run_id: run.id)

    expect(plan(result, :retry_failed_step)).to have_attributes(auto_executable: true)
    expect(plan(result, :retry_workflow)).to be_nil
    expect(AutoRetryAttempt.where(workflow: workflow).pluck(:retry_kind)).to eq([ "failed_step" ])
  end

  it "retries an implement step in place when its declaration allows it" do
    failed_at = Time.current
    job.update_columns(state: "running")
    workflow.update_columns(state: "failed", finished_at: failed_at, cleaned_up_at: nil)
    step.update_columns(kind: "implement", state: "failed", finished_at: failed_at)
    run.update_columns(state: "failed", agent_provider: "codex", finished_at: failed_at)
    RunFailureClassification.create!(
      run: run,
      classification: "missing_required_tool_call",
      retryable: true,
      confidence: 1.0,
      reason: "agent did not call its required tool",
      classified_at: failed_at
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile_and_execute(run_id: run.id)

    expect(plan(result, :retry_failed_step)).to have_attributes(auto_executable: true)
    expect(plan(result, :retry_workflow)).to be_nil
  end

  it "does not schedule retries for operator-only grader failure repair ticks" do
    assert_reconcile_idempotent!(
      step_kind: "preflight_grader_collect",
      provider: "claude",
      classification: "grader_failure",
      reason: "preflight migration-baselines failed",
      expected_action: :operator_review_retryable_failure
    )
  end

  it "does not schedule duplicate failed-step attempts for repeated Codex resume failure repair ticks" do
    assert_reconcile_idempotent!(
      step_kind: "summarize",
      provider: "codex",
      classification: "agent_resume_unavailable",
      reason: "Codex resume state was unavailable",
      expected_action: :retry_failed_step
    )
  end

  it "executes unambiguous Job state drift repairs" do
    run.update_columns(state: "succeeded", finished_at: Time.current)
    step.update_columns(state: "succeeded", finished_at: Time.current)
    workflow.update_columns(state: "succeeded", finished_at: Time.current)
    job.update_columns(state: "running", pr_number: 123, branch_name: "syrus/issue-42-#{job.id}")

    result = reconcile_and_execute(job_id: job.id)

    expect(kind(result, :unambiguous_job_state_drift)).to be_present
    expect(plan(result, :reconcile_job_state)).to have_attributes(auto_executable: true)
    expect(job.reload.state).to eq("implemented")
    expect(result.repair_executions.map(&:status)).to include("applied")
  end

  it "escalates retryable failures when the retry budget is exhausted" do
    step.update_columns(kind: "grader", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "timeout",
      retryable: true,
      confidence: 0.85,
      reason: "grader timed out",
      classified_at: Time.current
    )
    # Spent attempts were performed, each on the earlier Run it retried; a
    # pending one would be waited for instead (F171).
    AutoRetryAttempt::MAX_ATTEMPTS.times do |index|
      earlier = Run.create!(job: job, step: step, trigger_kind: run.trigger_kind, state: "skipped")
      earlier.update_columns(state: "failed", finished_at: (index + 2).minutes.ago, created_at: (index + 3).minutes.ago)
      AutoRetryAttempt.create!(
        job: job,
        workflow: workflow,
        run: earlier,
        agent_provider: run.agent_provider,
        failure_classification: "timeout",
        retry_kind: "failed_step",
        attempt_number: index + 1,
        scheduled_at: Time.current,
        performed_at: Time.current
      )
    end
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :operator_review_retry_budget_exhausted)

    expect(repair_plan.auto_executable).to eq(false)
    expect(repair_plan.preconditions["retry_budget_available"]).to eq(false)
  end

  # Regression: the auto-retry ladder budgeted per classification only, so a
  # deterministic timeout that had already failed identically in place kept
  # getting fresh workflows. It now shares Runs::RepeatedFailure's budget.
  it "escalates a failure that repeated with the same fingerprint before the ladder is spent" do
    step.update_columns(kind: "implement", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", finished_at: Time.current)
    (Runs::RepeatedFailure::MAX_IDENTICAL_FAILURES - 1).times do
      earlier = Run.create!(job: job, step: step, trigger_kind: run.trigger_kind, state: "skipped")
      earlier.update_columns(state: "failed", finished_at: 1.minute.ago)
      RunDiagnostic.create!(run: earlier, error_class: "Timeout::Error", error_message: "execution expired")
    end
    RunDiagnostic.create!(run: run, error_class: "Timeout::Error", error_message: "execution expired")
    RunFailureClassification.find_or_initialize_by(run_id: run.id).update!(
      classification: "timeout", retryable: true, confidence: 0.85, reason: "timed out", classified_at: Time.current
    )
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :operator_review_retry_budget_exhausted)

    expect(AutoRetryAttempt.where(job: job)).to be_empty
    expect(repair_plan).to be_present
    expect(repair_plan.preconditions).to include("retry_budget_available" => false,
                                                 "identical_failures" => Runs::RepeatedFailure::MAX_IDENTICAL_FAILURES)
  end

  it "treats retry-launch rejections as consumed retry budget" do
    step.update_columns(kind: "implement", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current, cleaned_up_at: nil)
    run.update_columns(state: "failed", agent_outcome: "agent_gave_up_waiting", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "agent_gave_up_waiting",
      retryable: true,
      confidence: 0.9,
      reason: "agent gave up waiting",
      classified_at: Time.current
    )
    AutoRetryAttempt::MAX_ATTEMPTS.times do |index|
      AutoRetryAttempt.create!(
        job: job,
        workflow: workflow,
        run: run,
        agent_provider: run.agent_provider,
        failure_classification: "agent_gave_up_waiting",
        retry_kind: "resume_failed_step",
        attempt_number: index + 1,
        scheduled_at: Time.current,
        skipped_reason: "The initial workflow has not run yet - start or wait for it before retrying."
      )
    end
    allow(File).to receive(:directory?).and_call_original
    allow(File).to receive(:directory?).with(WorkflowWorkspace.path_for(workflow)).and_return(true)

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :operator_review_retry_budget_exhausted)

    expect(repair_plan).to be_present
    expect(repair_plan.preconditions["retry_budget_available"]).to eq(false)
  end

  it "classifies nonretryable semantic and git failures" do
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "git_conflict",
      retryable: false,
      confidence: 0.9,
      reason: "manual conflict resolution required",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)
    issue = kind(result, :nonretryable_semantic_git_failure)

    expect(issue.safe_to_auto_repair).to eq(false)
    expect(issue.evidence["classification"]).to eq("git_conflict")
    expect(plan(result, :operator_review_nonretryable_failure).auto_executable).to eq(false)
  end

  it "uses WorkDefinition retry policy to rebuild nonretryable WorkUnit attempts" do
    train = MergeTrain.create!(repository: job.repository, base_branch: job.repository.default_branch, priority: "medium")
    MergeTrainMember.create!(merge_train: train, job: job, position: 0)
    update_columns_with_artifacts(workflow, trigger_kind: "merge_train",
      state: "failed",
      finished_at: Time.current,
      artifacts: { "merge_train_id" => train.id }
    )
    step.update_columns(kind: "merge_train_build", state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", finished_at: Time.current)
    attach_work_unit(workflow, kind: "job_bundle", state: "failed", member_jobs: [ job ])
    RunFailureClassification.create!(
      run: run,
      classification: "git_conflict",
      retryable: false,
      confidence: 0.9,
      reason: "bundle integration conflict",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :rebuild_merge_train)

    expect(repair_plan.auto_executable).to eq(true)
    expect(repair_plan.preconditions).to include(
      "work_unit_kind" => "job_bundle",
      "trigger_kind" => "merge_train",
      "rebuild_path_available" => true
    )
  end

  # Regression: the rebuild repair relaunched a failed train whose
  # runaway-protected member had already spent its operator consent; with the
  # dispatcher now refusing it, planning it would be skipped on every pass.
  it "hands a train held by runaway protection to the operator instead of planning a rebuild" do
    train = MergeTrain.create!(repository: job.repository, base_branch: job.repository.default_branch, priority: "medium",
                               state: "failed", finished_at: Time.current)
    MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
    job.update_columns(runaway_protection: "too_many_failed_workflows", runaway_protection_at: 1.hour.ago)
    update_columns_with_artifacts(workflow, trigger_kind: "merge_train",
      state: "failed",
      finished_at: Time.current,
      artifacts: { "merge_train_id" => train.id }
    )
    step.update_columns(kind: "merge_train_build", state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", finished_at: Time.current)
    attach_work_unit(workflow, kind: "job_bundle", state: "failed", member_jobs: [ job ])
    RunFailureClassification.create!(
      run: run,
      classification: "git_conflict",
      retryable: false,
      confidence: 0.9,
      reason: "bundle integration conflict",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)

    expect(plan(result, :rebuild_merge_train)).to be_nil
    held = plan(result, :operator_review_runaway_protected_train)
    expect(held.auto_executable).to eq(false)
    expect(held.preconditions).to include("runaway_hold" => true, "work_unit_kind" => "job_bundle")
    expect(held.reason).to include(job.slug)
  end

  it "does not keep alarming on a nonretryable failure once a newer workflow has superseded it" do
    run.update_columns(state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "git_conflict",
      retryable: false,
      confidence: 0.9,
      reason: "manual conflict resolution required",
      classified_at: Time.current
    )
    newer = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: workflow.agent_provider)
    newer.update!(state: "succeeded")

    result = reconcile(run_id: run.id)

    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(plan(result, :operator_review_nonretryable_failure)).to be_nil
  end

  it "escalates non-idempotent publication step failures" do
    step.update_columns(kind: "pr_open", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "git_non_fast_forward",
      retryable: false,
      confidence: 0.95,
      reason: "branch changed before push",
      classified_at: Time.current
    )

    result = reconcile(run_id: run.id)
    repair_plan = plan(result, :operator_review_nonretryable_failure)

    expect(repair_plan.auto_executable).to eq(false)
    expect(repair_plan.preconditions["step_repair_semantics"]).to eq("publication")
  end

  it "offers the operator a no-change decision for a declared pr_open no-commits problem" do
    step.update_columns(kind: "pr_open", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", finished_at: Time.current)
    run.create_run_diagnostic!(
      error_class: "Octokit::UnprocessableEntity",
      error_message: "GitHub rejected the PR because its refs have no commits between them",
      problem_code: "pr_open_no_commits_between",
      problem_provenance: "structured"
    )

    result = reconcile(run_id: run.id)
    repair_plan = result.repair_plans.find { |candidate| candidate.issue_kind == "retryable_run_failure" }

    expect(kind(result, :retryable_run_failure)).to be_present
    expect(repair_plan).to have_attributes(
      auto_executable: false,
      preconditions: hash_including("operator_rung" => "close_no_change")
    )
    expect(plan(result, :retry_workflow)).to be_nil
    expect(run.reload.run_failure_classification).to have_attributes(
      classification: "pr_open_no_commits_between",
      retryable: true
    )
  end

  it "does not escalate stale pr_open divergence after a newer workflow published the same branch" do
    job.update!(pr_number: 77, branch_name: "syrus/direct-#{job.id}")
    step.update_columns(kind: "pr_open", state: "failed", finished_at: Time.current)
    workflow.update_columns(state: "failed", finished_at: Time.current)
    run.update_columns(state: "failed", finished_at: Time.current)
    RunFailureClassification.create!(
      run: run,
      classification: "git_non_fast_forward",
      retryable: false,
      confidence: 0.95,
      reason: "branch changed before push",
      classified_at: Time.current
    )
    newer = Workflow.create!(job: job, trigger_kind: "retry", agent_provider: workflow.agent_provider)
    newer.update!(state: "succeeded", artifacts: { "publication_branch" => job.branch_name })

    result = reconcile(run_id: run.id)

    expect(kind(result, :nonretryable_semantic_git_failure)).to be_nil
    expect(plan(result, :operator_review_nonretryable_failure)).to be_nil
  end

  # A failed Workflow keeps its queued tail for Retry-from-failed-step; only
  # the live Run under it is stale.
  it "cancels a stale queued Run inside a terminal failed Workflow and keeps its Step" do
    queued_tail = workflow.steps.where(state: "queued").where.not(id: step.id).first ||
      Step.create!(workflow: workflow, kind: "summarize", position: 99, state: "queued")
    queued_tail_run = queued_tail.runs.create!(
      job: job,
      user: job.user,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "queued",
      created_at: 10.minutes.ago,
      updated_at: 10.minutes.ago
    )
    run.update_columns(state: "failed", finished_at: 10.minutes.ago)
    step.update_columns(state: "failed", finished_at: 10.minutes.ago)
    workflow.update_columns(state: "failed", finished_at: 10.minutes.ago, cleaned_up_at: nil)

    result = reconcile_and_execute(workflow_id: workflow.id)
    issue = kind(result, :cleanup_blocked_by_active_descendants)

    expect(kind(result, :queued_run_without_queue_claim)).to be_nil
    expect(issue).to have_attributes(
      safe_to_auto_repair: true,
      recommended_repair_action: "cancel_terminal_workflow_active_descendants"
    )
    expect(plan(result, :cancel_terminal_workflow_active_descendants)).to have_attributes(
      auto_executable: true,
      target_type: "Workflow",
      target_id: workflow.id
    )
    expect(result.repair_executions).to include(repair_execution(:cancel_terminal_workflow_active_descendants, workflow))
    expect(workflow.reload).to be_failed
    expect(queued_tail.reload).to be_queued
    expect(queued_tail_run.reload).to be_cancelled
  end

  it "classifies provider rate limits from the circuit breaker" do
    decision = ProviderCircuitBreaker::Decision.new(
      provider: "claude",
      open: true,
      reason: "provider transient failures",
      retry_after: 10.minutes.from_now,
      failure_count: 5,
      job_count: 3,
      signature: "429",
      usage_limit: false
    )
    allow(ProviderCircuitBreaker).to receive(:open_circuits).and_return([ decision ])

    result = reconcile(job_id: job.id)
    issue = kind(result, :rate_limit)

    expect(issue.severity).to eq("warning")
    expect(issue.retry_after).to eq(decision.retry_after)
    expect(issue.recommended_repair_action).to eq("wait_for_provider_recovery")
    expect(plan(result, :schedule_retry_after_rate_limit)).to have_attributes(
      auto_executable: false,
      retry_after: decision.retry_after
    )
  end

  it "closes a stranded infrastructure job whose latest workflow already succeeded" do
    # Reproduces an infrastructure Job stuck at :implemented (or
    # any other open state) despite its infrastructure Workflow having
    # already finished. Nothing else in the normal chain revisits a Job
    # once it's out of :queued/:running, so this is the safety net.
    insight_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      kind: "main_grader",
      issue_number: nil,
      state: "implemented"
    )
    Workflow.create!(job: insight_job, trigger_kind: "main_grader", state: "succeeded", finished_at: Time.current)

    result = reconcile_and_execute

    expect(kind(result, :completed_infrastructure_job)).to have_attributes(
      severity: "info",
      safe_to_auto_repair: true,
      recommended_repair_action: "close_completed_infrastructure_job"
    )
    expect(plan(result, :close_completed_infrastructure_job)).to have_attributes(
      auto_executable: true,
      target_type: "Job",
      target_id: insight_job.id
    )
    expect(result.repair_executions).to include(repair_execution(:close_completed_infrastructure_job, insight_job))
    expect(insight_job.reload).to be_closed
    expect(insight_job.closure_reason).to eq("main_grader")
  end

  it "closes a stranded main branch repair job whose preflight already passed" do
    repair_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_number: nil,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      state: "implemented",
      pr_number: nil,
      external_pr_number: nil
    )
    Workflow.create!(
      job: repair_job,
      trigger_kind: "main_branch_repair",
      state: "succeeded",
      artifacts: { "preflight_passed" => true },
      finished_at: Time.current
    )

    result = reconcile_and_execute

    expect(kind(result, :completed_infrastructure_job)).to have_attributes(
      severity: "info",
      safe_to_auto_repair: true,
      recommended_repair_action: "close_completed_infrastructure_job"
    )
    expect(plan(result, :close_completed_infrastructure_job)).to have_attributes(
      auto_executable: true,
      target_type: "Job",
      target_id: repair_job.id
    )
    expect(result.repair_executions).to include(repair_execution(:close_completed_infrastructure_job, repair_job))
    expect(repair_job.reload).to be_closed
    expect(repair_job.closure_reason).to eq("preflight_passed")
  end

  it "classifies a stale non-progressing main branch repair while main remains broken" do
    job.repository.update!(
      main_branch_health_enabled: true,
      main_branch_repair_enabled: true,
      last_health_checked_sha: "427145bed",
      ci_health: "healthy",
      grader_health: "broken"
    )
    repair_job = Factories.job_record(
      user: job.user,
      repository: job.repository,
      kind: "direct",
      system_kind: Job::SYSTEM_KIND_MAIN_BRANCH_REPAIR,
      issue_number: nil,
      issue_title: Job::MAIN_BRANCH_REPAIR_TITLE,
      state: "triaging"
    )
    repair_job.update_columns(updated_at: 45.minutes.ago)

    result = reconcile(job_id: repair_job.id)

    expect(kind(result, :stuck_main_branch_repair_job)).to have_attributes(
      severity: "critical",
      safe_to_auto_repair: false,
      recommended_repair_action: "operator_review_main_branch_repair"
    )
    expect(plan(result, :operator_review_main_branch_repair)).to have_attributes(
      auto_executable: false,
      target_type: "Job",
      target_id: repair_job.id
    )
  end

  # A failed SolidQueue job keeps finished_at NULL forever, so the
  # unfinished-RunJob query accumulates every RunJob that ever failed. On
  # production that was 1,775 rows -- 1,751 of them permanently dead, oldest a
  # month old -- fanned into four `job_id IN (...)` queries, one of which hits
  # a 272MB failed-executions table, to serve 24 live rows. The parse always
  # discarded them; the queries must not carry them either.
  describe "SolidQueue capture scoping" do
    # Bound values, not SQL text: the fan-out is a prepared statement, so the
    # ids only appear as binds.
    def captured_execution_binds
      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]
        next unless payload[:sql].to_s.include?("solid_queue_failed_executions") ||
                    payload[:sql].to_s.include?("solid_queue_ready_executions")

        binds = Array(payload[:binds]).map { |bind| bind.respond_to?(:value) ? bind.value : bind }
        queries << binds
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      queries
    end

    it "does not query executions for RunJobs belonging to other Runs" do
      solid_queue_run_job(run, ready: true)

      other_job = Factories.job(agent_provider: "claude")
      other_run = other_job.latest_workflow.first_step.runs.first
      stranded = solid_queue_run_job(other_run, failed: true, created_at: 30.days.ago)

      bind_sets = captured_execution_binds { reconcile(run_id: run.id) }

      expect(bind_sets).not_to be_empty, "expected the reconciler to fan out over queue executions"
      bind_sets.each do |binds|
        expect(binds).not_to include(stranded.id),
          "fan-out still carries the unrelated queue job #{stranded.id}: binds=#{binds.inspect}"
      end
    end

    it "bounds the unfinished RunJob load to jobs created after the scoped Runs" do
      run.update!(created_at: 10.minutes.ago)
      solid_queue_run_job(run, ready: true, created_at: 9.minutes.ago)

      other_job = Factories.job(agent_provider: "claude")
      other_run = other_job.latest_workflow.first_step.runs.first
      solid_queue_run_job(other_run, failed: true, created_at: 30.days.ago)

      sql = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]
        next unless payload[:name] == "SolidQueue::Job Load"

        sql << payload[:sql].to_s
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { reconcile(run_id: run.id) }

      run_job_load = sql.find { |statement| statement.include?("class_name") && statement.include?("RunJob") } || sql.find { |statement| statement.include?("solid_queue_jobs") }
      expect(run_job_load).to include("created_at")
    end

    it "still reports queue state for the Run under reconciliation" do
      queue_job = solid_queue_run_job(run, ready: true)

      result = reconcile(run_id: run.id)

      expect(result.snapshot.solid_queue_jobs.map { |entry| entry[:id] }).to include(queue_job.id)
    end

    it "does not query executions when the scoped workflow has no Runs" do
      run.destroy!
      workflow.reload

      other_job = Factories.job(agent_provider: "claude")
      other_run = other_job.latest_workflow.first_step.runs.first
      solid_queue_run_job(other_run, failed: true, created_at: 30.days.ago)

      bind_sets = captured_execution_binds { reconcile(workflow_id: workflow.id) }

      expect(bind_sets).to be_empty
    end

    # `where(run_id:).or(where(workflow_id:))` cannot combine the two indexes
    # on MySQL and degrades to a full scan of spawned_processes — 382k rows and
    # 375MB on production, measured at 127.4 seconds against 0.99ms and 0.80ms
    # for the same predicates queried separately.
    it "collects spawned processes without OR-ing the two foreign keys" do
      by_run = SpawnedProcess.create!(
        run: run, kind: "agent", command: "claude --print", hostname: "worker-1", started_at: 5.minutes.ago
      )
      by_workflow = SpawnedProcess.create!(
        workflow: workflow, kind: "grader", command: "bin/rspec", hostname: "worker-1", started_at: 5.minutes.ago
      )
      unrelated = SpawnedProcess.create!(
        kind: "git", command: "git fetch", hostname: "worker-2", started_at: 5.minutes.ago
      )

      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        queries << payload[:sql].to_s if payload[:sql].to_s.include?("spawned_processes")
      end
      result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { reconcile(run_id: run.id) }

      expect(result.snapshot.spawned_process_ids).to include(by_run.id, by_workflow.id)
      expect(result.snapshot.spawned_process_ids).not_to include(unrelated.id)
      expect(queries).not_to be_empty
      queries.each do |sql|
        expect(sql).not_to match(/run_id.*\bOR\b.*workflow_id/im), "still OR-ing both foreign keys: #{sql}"
      end
    end

    it "keeps failure evidence for the reconciled Run" do
      run.start!
      run.save!
      queue_job = solid_queue_run_job(run, failed: true, error: "worker process died")

      result = reconcile(run_id: run.id)
      entry = result.snapshot.solid_queue_jobs.find { |candidate| candidate[:id] == queue_job.id }

      expect(entry).to include(failed: true)
      expect(entry[:error]).to be_present
    end
  end
end
