require "rails_helper"

RSpec.describe RetryFailedStepEnqueuer do
  def grade_retry_chain_template(repair: [ "implement" ], repair_first: false)
    [
      {
        "type" => "retry_until",
        "max_iterations" => 2,
        "repair" => repair,
        "check" => [ "grader_fanout", "grader_collect" ],
        "repair_first" => repair_first
      }
    ]
  end

  # Regression: a required security review whose Codex reviewer ended it
  # without a verdict was retried on Codex, which did the same again, and the
  # second miss failed the Workflow -- although the review's routing named
  # Claude first. Claude sat under its proactive usage threshold, which the
  # ordinary choice respects.
  describe "retrying a review whose reviewer never submitted a verdict" do
    let(:job) { Factories.job_record(state: "failed") }
    let(:owner) { job.owner_user || job.user }
    let(:workflow) { Workflow.create!(job:, trigger_kind: "initial", agent_provider: "codex").tap { _1.update_columns(state: "failed") } }
    let(:review) { Step.create!(workflow:, kind: "security_review", position: 3, state: "failed") }
    let(:claude_state) { { provider: "claude", state: "available", usage: { remaining_percent: 4.0 } } }

    before do
      owner.update!(claude_oauth_token: "oat-test", codex_auth_mode: "api_key", codex_api_key: "sk-test",
        provider_availability_pause_thresholds: { "claude" => 10 })
      ProviderRoutingRule.create!(
        scope_type: "user", scope_id: owner.id, trigger: { type: "step", kind: "security_review" },
        action: { type: "route", strategy: "fallback_order", candidates: [ { provider: "claude" }, { provider: "codex" } ] }
      )
      allow(AgentProviders::Claude).to receive(:refresh_stale_usage!)
      allow(AgentProviders::Codex).to receive(:refresh_stale_usage!)
      allow(App::ProviderAvailability).to receive(:for_user) do |_user, provider, **|
        provider == "claude" ? claude_state : { provider:, state: "available" }
      end
    end

    def fail_review_on!(provider, problem_code: Steps::AdversarialReview::MISSING_TOOL_CALL_PROBLEM_CODE)
      run = review.runs.create!(job:, trigger_kind: "initial", state: "failed", agent_provider: provider)
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", problem_code:)
    end

    it "runs the retry on the next routed provider, even one under its usage threshold" do
      fail_review_on!("codex")

      result = described_class.call(workflow:, failed_step: review)

      expect(result).to be_success
      expect(result.run).to have_attributes(agent_provider: "claude")
      expect(JobLog.where(run: result.run).pluck(:chunk).join).to include("this retry runs on claude")
    end

    # Regression: the second miss ended the required review as unavailable,
    # which only a new workflow attempt could repair, although another routed
    # provider could run the review.
    it "retries a review that ended as unavailable on the next routed provider" do
      fail_review_on!("codex")
      fail_review_on!("codex", problem_code: "review_execution_unavailable")

      expect(described_class.resumable?(workflow:, failed_step: review)).to be(true)
      result = described_class.call(workflow:, failed_step: review)

      expect(result).to be_success
      expect(result.run).to have_attributes(agent_provider: "claude")
    end

    it "keeps the provider after a failure of another kind" do
      fail_review_on!("codex", problem_code: "timeout")

      expect(described_class.call(workflow:, failed_step: review).run).to have_attributes(agent_provider: "codex")
    end

    context "when the next routed provider is actually unavailable" do
      let(:claude_state) { { provider: "claude", state: "rate_limited" } }

      it "keeps the provider" do
        fail_review_on!("codex")

        expect(described_class.call(workflow:, failed_step: review).run).to have_attributes(agent_provider: "codex")
      end
    end
  end

  it "retries the latest failed step instead of an obsolete earlier failure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(
      job: job, trigger_kind: "initial", model: "gpt-pinned", effort_level: "high"
    )
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    old_failure = Step.create!(workflow: workflow, kind: "grader_collect", position: 7)
    later_success = Step.create!(workflow: workflow, kind: "summarize", position: 22)
    terminal_failure = Step.create!(workflow: workflow, kind: "pr_open", position: 23)
    old_failure.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)
    later_success.update_columns(state: "succeeded", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
    terminal_failure.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to eq(terminal_failure)
    expect(terminal_failure.reload).to be_queued
    expect(terminal_failure.runs.last).to eq(result.run)
    expect(result.run).to have_attributes(model: "gpt-pinned", effort_level: "high")
    expect(old_failure.reload).to be_failed
    expect(old_failure.runs).to be_empty
  end

  it "selects a terminal-cleanup publication failure instead of a repaired grade-loop failure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    old_collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 7,
      state: "failed",
      iteration: 1,
      loop_id: "old-grade-loop",
      details: { Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true }
    )
    Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 14,
      state: "succeeded",
      iteration: 2,
      loop_id: "repaired-grade-loop"
    )
    publication = Step.create!(workflow: workflow, kind: "pr_open", position: 20, state: "failed")
    publication.runs.create!(job: job, trigger_kind: "initial", state: "failed")

    expect(described_class.failed_step_for(workflow)).to eq(publication)
    expect(described_class.failed_step_for(workflow)).not_to eq(old_collect)
  end

  it "does not create a duplicate run when two retry callers loaded the same failed step" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(workflow: workflow, kind: "implement", position: 1)
    failed_step.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)

    first_workflow_snapshot = Workflow.find(workflow.id)
    second_workflow_snapshot = Workflow.find(workflow.id)
    first_step_snapshot = Step.find(failed_step.id)
    second_step_snapshot = Step.find(failed_step.id)

    first_result = described_class.call(workflow: first_workflow_snapshot, failed_step: first_step_snapshot)
    second_result = described_class.call(workflow: second_workflow_snapshot, failed_step: second_step_snapshot)

    expect(first_result).to be_success
    expect(second_result).not_to be_success
    expect(second_result.error).to eq("Workflow is not in a failed state.")
    expect(failed_step.runs.count).to eq(1)
    expect(failed_step.runs.sole).to eq(first_result.run)
  end

  it "retries a preflight grader without applying grade-loop collector handling" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "main_grader", state: "failed")
    fanout = Step.create!(workflow: workflow, kind: "preflight_grader_fanout", position: 1, state: "succeeded")
    grader = Step.create!(
      workflow: workflow,
      kind: "preflight_grader",
      position: 2,
      state: "failed",
      details: { "remediation" => "resume_step" }
    )
    collect = Step.create!(workflow: workflow, kind: "preflight_grader_collect", position: 3, state: "cancelled")
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 4, state: "cancelled")
    fanout.update!(next_step: grader)
    grader.update!(next_step: collect)
    collect.update!(next_step: summarize)

    result = described_class.call(workflow: workflow, failed_step: grader, restart_grade_loop: false)

    expect(result).to be_success
    expect(result.step).to eq(grader)
    expect(grader.reload).to be_queued
    expect(collect.reload).to be_queued
    expect(summarize.reload).to be_queued
    expect(workflow.steps.where(kind: "grader")).to be_empty
  end

  # Run creation in the dispatcher refuses a Step that already has an active
  # Run; the retry path did not. A Step marked failed while its Run is still
  # live (e.g. reconciled from a terminal run record) got a second active Run.
  # formal/SyrusModel/StepRuns.lean.
  it "does not add a second active Run to a failed Step whose Run is still live" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(workflow: workflow, kind: "implement", position: 1)
    failed_step.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)
    live = failed_step.runs.create!(job: job, trigger_kind: "initial", agent_provider: job.agent_provider)
    live.update_columns(state: "running", started_at: 9.minutes.ago)

    result = described_class.call(workflow: workflow, failed_step: failed_step)

    expect(result).not_to be_success
    expect(failed_step.runs.active.pluck(:id)).to eq([ live.id ])
  end

  it "does not retry a tail step in place across a failed retry-until barrier" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    barrier = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 10,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop"
    )
    failed_tail = Step.create!(workflow: workflow, kind: "test_plan", position: 12, state: "failed")
    barrier.update!(next_step: failed_tail)

    expect(described_class.failed_step_for(workflow)).to be_nil

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_success
    expect(result.error).to eq("No failed step to retry.")
    expect(failed_tail.reload).to be_failed
    expect(failed_tail.runs).to be_empty
  end

  # Regression: finding the retryable step -- which the Job page does on every
  # load -- selected loop iterations and failed Steps with ORDER BY position.
  # Those filters keep MySQL off the (workflow_id, position) index, so it
  # filesorted whole step rows and the Job page returned 500 with `Out of sort
  # memory`.
  it "finds the failed grade-loop step without sorting whole step rows" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded",
      iteration: 1, loop_id: "grade-loop")
    Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed", iteration: 1,
      loop_id: "grade-loop", details: { "name" => "rspec", "required" => true, "output" => "x" * 2_048 })
    Step.create!(workflow: workflow, kind: "grader", position: 6, state: "cancelled", iteration: 1,
      loop_id: "grade-loop", details: { "name" => "e2e", "required" => true })
    Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "failed", iteration: 1,
      loop_id: "grade-loop")

    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
    begin
      @step = described_class.failed_step_for(workflow.reload)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    expect(@step).to eq(fanout)
    whole_row_unbounded_sorts = statements.select do |sql|
      sql.match?(/select\s+[`"]?steps[`"]?\.\*/i) && sql.match?(/\border by\b/i) && !sql.match?(/\blimit\b/i)
    end
    expect(whole_row_unbounded_sorts).to be_empty
  end

  it "retries the whole grade loop from fanout when collect fails" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(
      state: "failed",
      started_at: 10.minutes.ago,
      finished_at: 1.minute.ago,
      failure_reason: "loop_exhausted_after_grader_failure"
    )
    workflow.update!(artifacts: { "failure_reason" => "loop_exhausted_after_grader_failure" })

    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop"
    )
    failed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "migration-lint", "required" => true }
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 6,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop"
    )
    fanout.update!(next_step: failed_grader)
    failed_grader.update!(next_step: collect)
    fanout.runs.create!(job: job, trigger_kind: "retry", state: "succeeded")
    failed_grader.runs.create!(job: job, trigger_kind: "retry", state: "failed")
    collect.runs.create!(job: job, trigger_kind: "retry", state: "failed")

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    new_fanout = result.step
    new_collect = new_fanout.next_step

    expect(new_fanout).to have_attributes(kind: "grader_fanout", iteration: 1)
    expect(new_fanout.loop_id).not_to eq(fanout.loop_id)
    expect(new_collect).to have_attributes(kind: "grader_collect", iteration: 1)
    expect(fanout.reload).to be_succeeded
    expect(failed_grader.reload).to be_failed
    expect(collect.reload).to be_failed
    expect(collect).to be_retry_until_barrier_superseded
    expect(result.run.step).to eq(new_fanout)
    expect(workflow.reload.failure_reason).to be_nil
    expect(workflow.artifact("failure_reason")).to be_nil

    new_collect.update!(state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
    expect(workflow.reload).not_to be_uncleared_retry_until_barrier
  end

  it "recovers an automatically failed fanout inside the current grade-loop iteration" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "failed",
      iteration: 2,
      loop_id: "grade-loop"
    )
    grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants",
      details: { "name" => "tests", "required" => true }
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 6,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 7, state: "cancelled")
    fanout.update!(next_step: collect)
    grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
    collect.update!(next_step: summarize, depends_on_ids: [ grader.id ])
    fanout.runs.create!(job: job, trigger_kind: "initial", state: "failed")

    result = described_class.call(workflow: workflow, restart_grade_loop: false)

    expect(result).to be_success
    expect(result.step).to eq(fanout)
    expect(fanout.reload).to have_attributes(state: "queued", iteration: 2, loop_id: "grade-loop")
    expect(grader.reload).to be_queued
    expect(collect.reload).to be_queued
    expect(summarize.reload).to be_queued
    expect(workflow.steps.where(kind: "grader_fanout").count).to eq(1)
    expect(workflow.artifact("manual_grade_loop_restarts")).to be_nil
  end

  it "recovers a cancelled grade-loop step after its failed run was retained" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 5,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    fanout.update!(next_step: collect)
    failed_run = fanout.runs.create!(
      job: job,
      trigger_kind: "initial",
      state: "failed",
      agent_outcome: "worker_died",
      finished_at: 1.minute.ago
    )

    result = described_class.call(workflow: workflow, failed_step: fanout, restart_grade_loop: false)

    expect(result).to be_success
    expect(result.step).to eq(fanout)
    expect(fanout.reload).to have_attributes(state: "queued", cancellation_reason: nil)
    expect(fanout.runs.order(:id)).to eq([ failed_run, result.run ])
    expect(collect.reload).to be_queued
  end

  it "raises a clear retry error when the selected fanout cannot be reopened" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "succeeded",
      iteration: 2,
      loop_id: "grade-loop"
    )
    grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants",
      details: { "name" => "tests", "required" => true }
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 6,
      state: "cancelled",
      iteration: 2,
      loop_id: "grade-loop",
      cancellation_reason: "cancel_terminal_workflow_active_descendants"
    )
    fanout.update!(next_step: collect)
    grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
    collect.update!(depends_on_ids: [ grader.id ])
    fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded", finished_at: 2.minutes.ago)

    expect(described_class.failed_step_for(workflow)).to eq(fanout)

    expect do
      described_class.call(workflow: workflow, restart_grade_loop: false)
    end.to raise_error(described_class::Error)
    expect(fanout.reload).to be_succeeded
    expect(collect.reload).to be_cancelled
  end

  it "restarts a cancelled grade loop before retrying a downstream failure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    passed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "tests", "required" => true }
    )
    cancelled_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 6,
      state: "cancelled",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "lint", "required" => true }
    )
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    downstream = Step.create!(workflow: workflow, kind: "coverage_analyze", position: 8, state: "failed")
    fanout.update!(next_step: passed_grader)
    passed_grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
    cancelled_grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
    collect.update!(next_step: downstream, depends_on_ids: [ passed_grader.id, cancelled_grader.id ])
    fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    passed_grader.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    collect.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    downstream.runs.create!(job: job, trigger_kind: "initial", state: "failed")

    expect(described_class.failed_step_for(workflow)).to eq(fanout)
    # Regression: the dashboard and Job page ask about the step failed_step_for
    # picked; refusing it as an explicit target raised and 500'd the dashboard.
    expect(described_class.resume_eligibility(workflow: workflow, failed_step: fanout).step).to eq(fanout)
    expect(described_class.resumable?(workflow: workflow, failed_step: fanout)).to be(true)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to have_attributes(kind: "grader_fanout", iteration: 1, state: "queued")
    expect(result.step.loop_id).not_to eq("grade-loop")
    expect(downstream.reload).to be_failed
  end

  # Regression: a failed collect restarts its grade loop from the succeeded
  # fanout. The retry mode and the admin retry endpoint hand that fanout back
  # as the explicit target, and refusing it raised an ArgumentError (a 500).
  it "accepts the grade-loop fanout failed_step_for picked as an explicit target" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    grader = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed", iteration: 1, loop_id: "grade-loop",
      details: { "name" => "tests", "required" => true })
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 6, state: "failed", iteration: 1, loop_id: "grade-loop")
    fanout.update!(next_step: grader)
    grader.update!(next_step: collect, depends_on_ids: [ fanout.id ])
    collect.update!(depends_on_ids: [ grader.id ])
    fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    grader.runs.create!(job: job, trigger_kind: "initial", state: "failed")
    collect.runs.create!(job: job, trigger_kind: "initial", state: "failed")

    expect(described_class.failed_step_for(workflow)).to eq(fanout)

    result = described_class.call(workflow: workflow, failed_step: fanout)

    expect(result).to be_success
    expect(result.step).to have_attributes(kind: "grader_fanout", state: "queued")
  end

  # Regression: treating the failed collect as the succeeded fanout's recovery
  # source let the collect's infrastructure remediation (restart the
  # workflow) veto the grade-loop restart the recovery plan chose, so an
  # approved Job whose graders failed on infrastructure could not be retried.
  it "keeps a grade-loop restart eligible when the failed collect was an infrastructure failure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 5, state: "failed", iteration: 1, loop_id: "grade-loop")
    fanout.update!(next_step: collect)
    collect.update!(depends_on_ids: [ fanout.id ])
    fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    run = collect.runs.create!(job: job, trigger_kind: "initial", state: "failed")
    run.create_run_failure_classification!(classification: "source_snapshot_metadata_invalid", retryable: true,
      confidence: 1.0, classified_at: Time.current)

    expect(described_class.failed_step_for(workflow)).to eq(fanout)
    expect(described_class.resume_eligibility(workflow: workflow, failed_step: fanout)).to be_eligible
  end

  it "ignores cancelled graders from an earlier iteration when the latest iteration completed" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    old_fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    Step.create!(workflow: workflow, kind: "grader", position: 5, state: "cancelled", iteration: 1, loop_id: "grade-loop", details: { "required" => true })
    Step.create!(workflow: workflow, kind: "grader_collect", position: 6, state: "failed", iteration: 1, loop_id: "grade-loop")
    new_fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 7, state: "succeeded", iteration: 2, loop_id: "grade-loop")
    Step.create!(workflow: workflow, kind: "grader", position: 8, state: "succeeded", iteration: 2, loop_id: "grade-loop", details: { "required" => true })
    Step.create!(workflow: workflow, kind: "grader_collect", position: 9, state: "succeeded", iteration: 2, loop_id: "grade-loop")
    downstream = Step.create!(workflow: workflow, kind: "coverage_analyze", position: 10, state: "failed")
    old_fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    new_fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    downstream.runs.create!(job: job, trigger_kind: "initial", state: "failed")

    expect(described_class.failed_step_for(workflow)).to eq(downstream)
  end

  it "appends a restarted grade loop after every prior grade-loop attempt" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    failed_fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "failed-loop")
    failed_collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 5, state: "failed", iteration: 1, loop_id: "failed-loop")
    prior_restart_fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 6, state: "succeeded", iteration: 1, loop_id: "prior-restart")
    prior_restart_collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "succeeded", iteration: 1, loop_id: "prior-restart")
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 8, state: "cancelled")
    failed_fanout.update!(next_step: failed_collect)
    failed_collect.update!(next_step: prior_restart_fanout)
    prior_restart_fanout.update!(next_step: prior_restart_collect)
    prior_restart_collect.update!(next_step: summarize)
    failed_fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    failed_collect.runs.create!(job: job, trigger_kind: "initial", state: "failed")
    prior_restart_fanout.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")
    prior_restart_collect.runs.create!(job: job, trigger_kind: "initial", state: "succeeded")

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(workflow.steps.reorder(:position, :id).pluck(:loop_id, :kind)).to eq([
      [ "failed-loop", "grader_fanout" ],
      [ "failed-loop", "grader_collect" ],
      [ "prior-restart", "grader_fanout" ],
      [ "prior-restart", "grader_collect" ],
      [ result.step.loop_id, "grader_fanout" ],
      [ result.step.loop_id, "grader_collect" ],
      [ nil, "summarize" ]
    ])
    expect(prior_restart_collect.reload.next_step).to eq(result.step)
    expect(result.step.next_step.next_step).to eq(summarize)
  end

  # grader_collect fails "due to infrastructure" when every failing required
  # grader failed for a transient reason (a timeout, a dead worker). Retrying
  # that collect only re-read the same failed grader and failed again within
  # a second: in production one grader timeout bought fifty minutes of such
  # retries and then a failed Job. Outside a retry-until loop (which regrades
  # on its own) the retry has to run the failed graders again.
  it "retries the failed graders, not the collect, when collect failed only on grader infrastructure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded")
    timed_out = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed",
                             details: { "name" => "rspec-focused", "required" => true })
    passing = Step.create!(workflow: workflow, kind: "grader", position: 6, state: "succeeded",
                           details: { "name" => "lint", "required" => true })
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "failed",
                           details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true })
    fanout.update!(next_step: timed_out)
    timed_out.update!(next_step: collect)
    passing.update!(next_step: collect)
    [ fanout, timed_out, passing, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "initial", state: step.succeeded? ? "succeeded" : "failed")
    end

    result = described_class.call(workflow: workflow, failed_step: collect)

    expect(result).to be_success
    expect(result.step).to eq(timed_out)
    expect(timed_out.reload).to be_queued
    expect(timed_out.runs.where(state: "queued")).to exist
    expect(collect.reload).to be_queued
    expect(collect.runs.where(state: "queued")).not_to exist
    expect(passing.reload).to be_succeeded
  end

  # Inside a retry-until loop the recovery plan for an infrastructure failure
  # is "rerun the iteration", targeting the iteration's fanout, which already
  # succeeded. The loop path reopened the target as if it had failed and
  # raised "cannot be reopened from succeeded", so every such retry crashed.
  it "reruns a grade-loop iteration from its succeeded fanout when the recovery plan targets it" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded",
                          iteration: 1, loop_id: "grade-loop")
    grader = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed", iteration: 1,
                          loop_id: "grade-loop", details: { "name" => "rspec-focused", "required" => true })
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 6, state: "failed", iteration: 1,
                           loop_id: "grade-loop", details: { "failure_code" => "worker_died" })
    fanout.update!(next_step: grader)
    grader.update!(next_step: collect)
    [ fanout, grader, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "retry", state: step.succeeded? ? "succeeded" : "failed")
    end

    # An automatic retry reruns the iteration; it never restarts the loop.
    result = described_class.call(workflow: workflow, failed_step: fanout, restart_grade_loop: false)

    expect(result).to be_success
    expect(fanout.reload).to be_queued
    expect(fanout.runs.where(state: "queued")).to exist
    expect(collect.reload).to be_queued
  end

  # The recovery plan for a grader timeout targets the grade section's start
  # (the fanout), not the collect. Automatic and operator retries pass that
  # target, so the retry must still run the graders that failed.
  it "retries the failed graders when the recovery plan targets the grade section's fanout" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded")
    passing = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "succeeded",
                           details: { "name" => "lint", "required" => true })
    timed_out = Step.create!(workflow: workflow, kind: "grader", position: 6, state: "failed",
                             details: { "name" => "rspec-focused", "required" => true })
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "failed",
                           details: { Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true,
                                      "failure_code" => "timeout" })
    fanout.update!(next_step: passing)
    passing.update!(next_step: collect)
    timed_out.update!(next_step: collect)
    [ fanout, passing, timed_out, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "initial", state: step.succeeded? ? "succeeded" : "failed")
    end

    plan = Recovery::Plan.for(workflow, step: collect, run: collect.runs.last)
    result = described_class.call(workflow: workflow, failed_step: plan.step)

    expect(result).to be_success
    expect(timed_out.reload.runs.where(state: "queued")).to exist
    expect(collect.reload.runs.where(state: "queued")).not_to exist
  end

  it "resets every grader in the batch under distributed-projection wiring" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop"
    )
    first_failed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "migration-lint", "required" => true }
    )
    passing_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 6,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "feature-slugs", "required" => true }
    )
    second_failed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 7,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "frontend-lint", "required" => true }
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 8,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop"
    )
    fanout.update!(next_step: first_failed_grader)
    first_failed_grader.update!(next_step: collect)
    passing_grader.update!(next_step: collect)
    second_failed_grader.update!(next_step: collect)
    [ fanout, first_failed_grader, passing_grader, second_failed_grader, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "retry", state: step.succeeded? ? "succeeded" : "failed")
    end

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    new_fanout = result.step
    new_collect = new_fanout.next_step

    expect(new_fanout).to have_attributes(kind: "grader_fanout", iteration: 1)
    expect(new_fanout.loop_id).not_to eq(fanout.loop_id)
    expect(new_collect).to have_attributes(kind: "grader_collect", iteration: 1)
    expect(fanout.reload).to be_succeeded
    expect(first_failed_grader.reload).to be_failed
    expect(second_failed_grader.reload).to be_failed
    expect(passing_grader.reload).to be_succeeded
    expect(collect.reload).to be_failed
    expect(collect).to be_retry_until_barrier_superseded
    expect(result.run.step).to eq(new_fanout)
  end

  it "resets every grader under the default legacy serial-chain wiring" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    # GraderFanout's default (non-distributed) wiring chains graders serially
    # -- g1.next_step = g2, g2.next_step = g3, and only the LAST grader's
    # next_step is grader_collect. failed_grader_before_collect picks the
    # highest-position *failed* grader as primary, which here is g2 -- a
    # middle grader whose own next_step points at g3 (succeeded), not at
    # grader_collect.
    fanout = Step.create!(
      workflow: workflow,
      kind: "grader_fanout",
      position: 4,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop"
    )
    first_failed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 5,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "migration-lint", "required" => true }
    )
    second_failed_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 6,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "frontend-lint", "required" => true }
    )
    later_passing_grader = Step.create!(
      workflow: workflow,
      kind: "grader",
      position: 7,
      state: "succeeded",
      iteration: 1,
      loop_id: "grade-loop",
      details: { "name" => "feature-slugs", "required" => true }
    )
    collect = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 8,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop"
    )
    fanout.update!(next_step: first_failed_grader)
    first_failed_grader.update!(next_step: second_failed_grader)
    second_failed_grader.update!(next_step: later_passing_grader)
    later_passing_grader.update!(next_step: collect)
    [ fanout, first_failed_grader, second_failed_grader, later_passing_grader, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "retry", state: step.succeeded? ? "succeeded" : "failed")
    end

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    new_fanout = result.step
    new_collect = new_fanout.next_step

    expect(new_fanout).to have_attributes(kind: "grader_fanout", iteration: 1)
    expect(new_fanout.loop_id).not_to eq(fanout.loop_id)
    expect(new_collect).to have_attributes(kind: "grader_collect", iteration: 1)
    expect(fanout.reload).to be_succeeded
    expect(first_failed_grader.reload).to be_failed
    expect(second_failed_grader.reload).to be_failed
    expect(later_passing_grader.reload).to be_succeeded
    expect(collect.reload).to be_failed
    expect(collect).to be_retry_until_barrier_superseded
    expect(result.run.step).to eq(new_fanout)
  end

  it "leaves old grader runs alone when starting the replacement grade-loop fanout" do
    job = Factories.job_record(state: "failed")
    Feature.find_or_create_by!(slug: "distributed_workflow_dag") do |feature|
      feature.category = "Operations"
      feature.name = "Distributed workflow DAG"
    end.update!(enabled: true)
    job.repository.update!(distributed_workflow_dag_enabled: true)
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    first_grader = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed", iteration: 1, loop_id: "grade-loop", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    second_grader = Step.create!(workflow: workflow, kind: "grader", position: 6, state: "succeeded", iteration: 1, loop_id: "grade-loop", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT)
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 7, state: "failed", iteration: 1, loop_id: "grade-loop")
    fanout.update!(next_step: first_grader)
    first_grader.update!(next_step: second_grader)
    second_grader.update!(next_step: collect)
    [ first_grader, second_grader ].each { |grader| grader.update!(depends_on_ids: [ fanout.id ]) }
    collect.update!(depends_on_ids: [ first_grader.id, second_grader.id ])
    [ fanout, first_grader, second_grader, collect ].each do |step|
      step.runs.create!(job: job, trigger_kind: "retry", state: step.succeeded? ? "succeeded" : "failed")
    end

    result = described_class.call(workflow: workflow)
    new_fanout = result.step
    new_collect = new_fanout.next_step

    expect(new_fanout).to have_attributes(kind: "grader_fanout", state: "queued")
    expect(new_collect).to have_attributes(kind: "grader_collect", state: "queued")
    expect(new_collect.depends_on_step_ids).to eq([ new_fanout.id ])
    expect(first_grader.reload).to be_failed
    expect(second_grader.reload).to be_succeeded
    expect(first_grader.runs.count).to eq(1)
    expect(second_grader.runs.count).to eq(1)
    expect(collect.reload).to be_failed
    expect(collect).to be_retry_until_barrier_superseded
  end

  it "cancels active work from the superseded grade loop before starting the replacement loop" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 4, state: "succeeded", iteration: 1, loop_id: "grade-loop")
    failed_grader = Step.create!(workflow: workflow, kind: "grader", position: 5, state: "failed", iteration: 1, loop_id: "grade-loop")
    running_grader = Step.create!(workflow: workflow, kind: "grader", position: 6, state: "running", iteration: 1, loop_id: "grade-loop")
    queued_grader = Step.create!(workflow: workflow, kind: "grader", position: 7, state: "queued", iteration: 1, loop_id: "grade-loop")
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 8, state: "failed", iteration: 1, loop_id: "grade-loop")
    fanout.update!(next_step: failed_grader)
    [ failed_grader, running_grader, queued_grader ].each { |grader| grader.update!(next_step: collect, depends_on_ids: [ fanout.id ]) }
    collect.update!(depends_on_ids: [ failed_grader.id, running_grader.id, queued_grader.id ])

    failed_grader.runs.create!(job: job, trigger_kind: "retry", state: "failed")
    running_run = running_grader.runs.create!(job: job, trigger_kind: "retry", state: "running", started_at: 2.minutes.ago)
    queued_run = queued_grader.runs.create!(job: job, trigger_kind: "retry", state: "queued")
    collect.runs.create!(job: job, trigger_kind: "retry", state: "failed")
    process = SpawnedProcess.create!(
      run: running_run,
      workflow: workflow,
      kind: "grader",
      command: "bin/test",
      hostname: "worker-a",
      started_at: 2.minutes.ago
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to have_attributes(kind: "grader_fanout", state: "queued")
    expect(result.step.loop_id).not_to eq("grade-loop")
    expect(failed_grader.reload).to be_failed
    expect(collect.reload).to be_failed
    expect(collect).to be_retry_until_barrier_superseded
    expect(running_grader.reload).to have_attributes(state: "cancelled", cancellation_reason: "manual_grade_loop_restart")
    expect(queued_grader.reload).to have_attributes(state: "cancelled", cancellation_reason: "manual_grade_loop_restart")
    expect(running_run.reload).to be_cancelled
    expect(queued_run.reload).to be_cancelled
    expect(process.reload.kill_requested_at).to be_present
  end

  it "restarts the grade loop from scratch when the repair step inside the loop fails" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "retry", chain_template: grade_retry_chain_template(repair_first: true))
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    repair = Step.create!(workflow: workflow, kind: "implement", position: 4, state: "failed", iteration: 1, loop_id: "grade-loop")
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 5, state: "cancelled", iteration: 1, loop_id: "grade-loop")
    collect = Step.create!(workflow: workflow, kind: "grader_collect", position: 6, state: "cancelled", iteration: 1, loop_id: "grade-loop")
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 7, state: "cancelled")
    repair.update!(next_step: fanout)
    fanout.update!(next_step: collect)
    collect.update!(next_step: summarize)
    repair.runs.create!(job: job, trigger_kind: "retry", state: "failed")

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    new_repair = result.step
    new_fanout = new_repair.next_step
    new_collect = new_fanout.next_step

    expect(new_repair).to have_attributes(kind: "implement", iteration: 1, state: "queued")
    expect(new_fanout).to have_attributes(kind: "grader_fanout", iteration: 1, state: "queued")
    expect(new_collect).to have_attributes(kind: "grader_collect", iteration: 1, state: "queued")
    expect(new_repair.loop_id).not_to eq(repair.loop_id)
    expect(repair.reload).to be_failed
    expect(fanout.reload).to be_cancelled
    expect(collect.reload).to be_cancelled
    expect(collect).to be_retry_until_barrier_superseded
    expect(summarize.reload).to be_queued
    expect(result.run.step).to eq(new_repair)
  end

  it "retries a tail step when a later retry-until barrier cleared the earlier failure" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)

    old_barrier = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 10,
      state: "failed",
      iteration: 1,
      loop_id: "grade-loop"
    )
    repair = Step.create!(workflow: workflow, kind: "implement", position: 11, state: "succeeded", iteration: 2, loop_id: "grade-loop")
    new_barrier = Step.create!(
      workflow: workflow,
      kind: "grader_collect",
      position: 12,
      state: "succeeded",
      iteration: 2,
      loop_id: "grade-loop"
    )
    failed_tail = Step.create!(workflow: workflow, kind: "test_plan", position: 13, state: "failed")
    old_barrier.update!(next_step: repair)
    repair.update!(next_step: new_barrier)
    new_barrier.update!(next_step: failed_tail)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to eq(failed_tail)
    expect(failed_tail.reload).to be_queued
    expect(failed_tail.runs.last).to eq(result.run)
  end

  it "can create a retry run that explicitly disables provider resume" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(workflow: workflow, kind: "test_plan", position: 7)
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow, disable_session_resume: true)

    expect(result).to be_success
    expect(result.run.parent_session_id).to eq(Steps::Base::DISABLE_AGENT_RESUME)
  end

  it "returns an active-work-lock result when retrying would contend with another WorkUnit" do
    job = Factories.job_record(state: "failed")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    unit = workflow.work_unit
    failed_step = workflow.steps.first
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.work_unit_locks.active.find_each(&:release!)
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    other_job = Factories.job_record(user: job.user, repository: job.repository, issue_number: 998)
    other_workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: other_job)
    other_unit = other_workflow.work_unit
    other_unit.update!(state: "running", started_at: Time.current)
    other_unit.work_unit_locks.create!(lock_key: "job:#{job.id}")

    blocker = described_class.preflight(workflow: workflow)
    result = described_class.call(workflow: workflow)

    expect(blocker).to have_attributes(
      reason_code: "active_work_lock",
      workflow_id: other_workflow.id,
      workflow_slug: other_workflow.slug,
      work_unit_id: other_unit.id,
      message: "Available after #{other_workflow.slug} finishes."
    )
    expect(result).not_to be_success
    expect(result).to be_active_work_lock
    expect(result.error).to eq("active_work_lock: Available after #{other_workflow.slug} finishes.")
    expect(workflow.reload).to be_failed
    expect(unit.reload).to be_failed
    expect(failed_step.reload).to be_failed
    expect(failed_step.runs).to be_empty
  end

  it "loads lock owners in one query for a multi-member retry preflight" do
    job = Factories.job_record(state: "failed")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    unit = workflow.work_unit
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.work_unit_locks.active.find_each(&:release!)
    3.times do |index|
      member = Factories.job_record(user: job.user, repository: job.repository, issue_number: 990 + index)
      unit.work_unit_members.create!(job: member, role: "member")
    end

    statements = []
    subscriber = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" }
    blocker = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      described_class.preflight(workflow: workflow)
    end

    lock_owner_queries = statements.grep(/FROM ["`]?work_unit_locks["`]?/i)
    expect(blocker).to be_nil
    expect(lock_owner_queries.size).to eq(1)
  end

  it "reports an implementing Epic sibling through the same preflight used by execution" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    sibling_job = Factories.job_record(user: job.user, repository: job.repository, issue_number: 997)
    sibling = Workflow.create!(job: sibling_job, trigger_kind: "initial", state: "running")
    allow(StepDispatcher).to receive(:epic_sibling_implementation_running).with(workflow).and_return(sibling)

    blocker = described_class.preflight(workflow: workflow)

    expect(blocker).to have_attributes(
      reason_code: "active_work_lock",
      workflow_id: sibling.id,
      workflow_slug: sibling.slug,
      work_unit_id: nil
    )
  end

  it "keeps the owning WorkUnit active when retrying in place" do
    job = Factories.job_record(state: "failed")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    unit = workflow.work_unit
    failed_step = workflow.steps.first
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    unit.work_unit_locks.active.find_each(&:release!)
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(workflow.reload).to be_running
    expect(unit.reload).to have_attributes(state: "running", finished_at: nil)
    expect(unit.work_unit_locks.active.pluck(:lock_key)).to eq([ "job:#{job.id}" ])
  end

  it "retries an explicitly targeted failed Step instead of a succeeded grade-loop fanout" do
    job = Factories.job_record(state: "failed")
    workflow = WorkUnits::Launcher.instantiate(kind: "initial", job: job)
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    fanout = Step.create!(workflow: workflow, kind: "grader_fanout", position: 20, state: "succeeded", loop_id: "grade-loop", iteration: 1)
    grader = Step.create!(workflow: workflow, kind: "grader", position: 21, state: "failed", loop_id: "grade-loop", iteration: 1, details: { "name" => "tests" })
    Step.create!(workflow: workflow, kind: "grader_collect", position: 22, state: "cancelled", loop_id: "grade-loop", iteration: 1)

    result = described_class.call(workflow: workflow, failed_step: grader, restart_grade_loop: false)

    expect(result).to be_success
    expect(result.step).to eq(grader)
    expect(grader.reload).to be_queued
    expect(fanout.reload).to be_succeeded
  end

  it "revives cancelled downstream steps when retrying a failed step in place" do
    job = Factories.job_record(state: "failed", pr_number: 807, branch_name: "syrus/direct-272")
    workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    respond = Step.create!(workflow: workflow, kind: "respond", position: 1)
    summarize = Step.create!(workflow: workflow, kind: "summarize_amend", position: 2)
    push = Step.create!(workflow: workflow, kind: "push", position: 3)
    respond.update!(next_step_id: summarize.id)
    summarize.update!(next_step_id: push.id)
    respond.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)
    cancellation_details = {
      "cancelled_by" => "terminal_workflow_cleanup",
      "cancelled_reason" => "cancel_terminal_workflow_active_descendants",
      "cancelled_workflow_id" => workflow.id,
      "cancelled_source_step_id" => respond.id,
      "kept_context" => "preserve me"
    }
    summarize.update_columns(
      state: "cancelled",
      started_at: 8.minutes.ago,
      finished_at: 8.minutes.ago,
      cancellation_reason: "cancel_terminal_workflow_active_descendants",
      details: cancellation_details
    )
    push.update_columns(
      state: "cancelled",
      started_at: 8.minutes.ago,
      finished_at: 8.minutes.ago,
      cancellation_reason: "cancel_terminal_workflow_active_descendants",
      details: cancellation_details
    )

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(workflow.reload).to be_running
    expect(respond.reload).to be_queued
    expect(summarize.reload).to be_queued
    expect(push.reload).to be_queued
    expect(summarize.cancellation_reason).to be_nil
    expect(summarize.details).to eq("kept_context" => "preserve me")
    expect(push.cancellation_reason).to be_nil
    expect(push.details).to eq("kept_context" => "preserve me")
    expect(result.run.step).to eq(respond)
  end

  # A failed Workflow whose failing Step was reopened for a rerun and then
  # failed in the same second: the Workflow's failure cancelled the fresh Run
  # before it started and left the Step queued. Stored rows in that shape
  # still resume from the failed Step.
  def failed_workflow_with_unstarted_retry
    job = Factories.job_record(state: "failed", pr_number: 808, branch_name: "syrus/issue-808")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 50.minutes.ago, finished_at: 1.minute.ago)
    implement = Step.create!(workflow: workflow, kind: "implement", position: 1)
    review = Step.create!(workflow: workflow, kind: "visual_review", position: 2)
    format = Step.create!(workflow: workflow, kind: "format", position: 3)
    implement.update!(next_step_id: review.id)
    review.update!(next_step_id: format.id)
    implement.update_columns(state: "succeeded", started_at: 49.minutes.ago, finished_at: 20.minutes.ago)
    failed_run = review.runs.create!(job: job, trigger_kind: "initial")
    failed_run.update_columns(state: "failed", started_at: 15.minutes.ago, finished_at: 1.minute.ago)
    failed_run.create_run_failure_classification!(
      classification: "missing_required_tool_call", retryable: true, confidence: 1.0, classified_at: 1.minute.ago
    )
    cancelled_run = review.runs.create!(job: job, trigger_kind: "initial")
    cancelled_run.update_columns(state: "cancelled", started_at: nil, finished_at: 1.minute.ago)
    [ workflow, review, failed_run, cancelled_run, format ]
  end

  it "finds the failed Step behind a retry Run its Workflow's failure cancelled before it started" do
    workflow, review, failed_run, = failed_workflow_with_unstarted_retry

    expect(described_class.failed_step_for(workflow)).to eq(review)
    expect(described_class.failure_evidence_run(review)).to eq(failed_run)
    expect(described_class.fresh_workflow_required_for?(review)).to be(false)
  end

  it "retries from that Step without restarting the Workflow" do
    workflow, review, failed_run, cancelled_run, format = failed_workflow_with_unstarted_retry

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to eq(review)
    expect(workflow.reload).to be_running
    expect(review.reload).to be_queued
    expect(result.run).to be_queued
    expect(result.run).not_to eq(failed_run)
    expect(result.run).not_to eq(cancelled_run)
    expect(format.reload).to be_queued
  end

  it "does not treat a queued Step whose cancelled Run had started as an unstarted retry" do
    workflow, review, _failed_run, cancelled_run, = failed_workflow_with_unstarted_retry
    cancelled_run.update_columns(started_at: 2.minutes.ago)

    expect(described_class.failed_step_for(workflow)).to be_nil
    expect(described_class.failure_evidence_run(review)).to eq(cancelled_run)
  end

  it "reruns cancelled publication unchanged after a recovered workflow lost its publication tail" do
    job = Factories.job_record(state: "failed", pr_number: nil, branch_name: "syrus/direct-134")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(
      state: "failed",
      failure_reason: "pr_publication_missing_after_success",
      started_at: 30.minutes.ago,
      finished_at: 1.minute.ago
    )
    workflow.update!(artifacts: { "failure_reason" => "pr_publication_missing_after_success" })
    prepare = Step.create!(workflow: workflow, kind: "prepare", position: 1)
    summarize = Step.create!(workflow: workflow, kind: "summarize", position: 2)
    test_plan = Step.create!(workflow: workflow, kind: "test_plan", position: 3)
    pr_open = Step.create!(workflow: workflow, kind: "pr_open", position: 4)
    prepare.update!(next_step_id: summarize.id)
    summarize.update!(next_step_id: test_plan.id)
    test_plan.update!(next_step_id: pr_open.id)
    prepare.update_columns(state: "succeeded", started_at: 29.minutes.ago, finished_at: 28.minutes.ago)
    summarize.update_columns(state: "succeeded", started_at: 3.minutes.ago, finished_at: 2.minutes.ago)
    test_plan.update_columns(state: "cancelled", started_at: 1.minute.ago, finished_at: 1.minute.ago, cancellation_reason: "stale failure cascade")
    pr_open.update_columns(state: "cancelled", started_at: 1.minute.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.step).to eq(pr_open)
    expect(workflow.reload).to be_running
    expect(test_plan.reload).to be_cancelled
    expect(pr_open.reload).to be_queued
    expect(result.run.step).to eq(pr_open)
  end

  it "ignores historical runs on an earlier cancelled tail step when publication never ran" do
    job = Factories.job_record(state: "failed", pr_number: nil, branch_name: "syrus/direct-134")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(
      state: "failed",
      failure_reason: "pr_publication_missing_after_success",
      started_at: 30.minutes.ago,
      finished_at: 1.minute.ago
    )
    workflow.update!(artifacts: { "failure_reason" => "pr_publication_missing_after_success" })
    test_plan = Step.create!(workflow: workflow, kind: "test_plan", position: 3)
    test_plan.update_columns(state: "cancelled", started_at: 1.minute.ago, finished_at: 1.minute.ago)
    test_plan.runs.create!(job: job, trigger_kind: "initial")
    pr_open = Step.create!(workflow: workflow, kind: "pr_open", position: 4, state: "cancelled")

    expect(described_class.failed_step_for(workflow)).to eq(pr_open)
  end

  it "re-enters the stack-base rebase branch when its trailing publication fails again" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    rebase = workflow.steps.create!(kind: "stack_base_agent_rebase", position: 3, state: "succeeded")
    validation = workflow.steps.create!(kind: "grader_collect", position: 4, state: "succeeded")
    publication = workflow.steps.create!(
      kind: "pr_open", position: 8, state: "failed", details: { "failure_code" => "stack_base_rebase_conflict" }
    )
    rebase.update!(next_step: validation)
    validation.update!(next_step: publication)
    run = publication.runs.create!(job: job, trigger_kind: "initial", state: "failed")
    run.create_run_failure_classification!(
      classification: "stack_base_rebase_conflict", retryable: false, confidence: 1.0,
      reason: "the parent moved again", classified_at: Time.current
    )

    result = described_class.call(workflow: workflow, failed_step: rebase)

    expect(result).to be_success
    expect(result.step).to eq(rebase)
    expect(result.run.step).to eq(rebase)
    expect(workflow.reload).to be_running
    expect(rebase.reload).to be_queued
    expect(validation.reload).to be_queued
    expect(publication.reload).to be_queued
    expect(validation.runs.active.count).to eq(1)
    expect(publication.runs.active.count).to eq(1)
  end

  it "waits when any step in a stack-base recovery branch still has an active Run" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    rebase = workflow.steps.create!(kind: "stack_base_agent_rebase", position: 3, state: "succeeded")
    publication = workflow.steps.create!(
      kind: "pr_open", position: 4, state: "failed", details: { "failure_code" => "stack_base_rebase_conflict" }
    )
    rebase.update!(next_step: publication)
    live_run = publication.runs.create!(
      job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago
    )
    live_run.create_run_failure_classification!(
      classification: "stack_base_rebase_conflict", retryable: false, confidence: 1.0,
      reason: "the parent moved again", classified_at: Time.current
    )

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_success
    expect(result.error).to eq("Step ##{publication.id} still has an active Run; wait for it to finish before retrying.")
    expect(workflow.reload).to be_failed
    expect(rebase.reload).to be_succeeded
    expect(publication.reload).to be_failed
    expect(rebase.runs).to be_empty
  end

  it "selects the causal workspace-recovery failure before an unstarted cancelled grade loop and tail" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "failed")
    review = workflow.steps.create!(kind: "adversarial_review", position: 1, state: "failed")
    workflow.steps.create!(kind: "grader_fanout", position: 2, state: "cancelled", loop_id: "grade-loop")
    workflow.steps.create!(kind: "grader_collect", position: 3, state: "cancelled", loop_id: "grade-loop")
    workflow.steps.create!(kind: "summarize", position: 4, state: "cancelled")
    run = review.runs.create!(job: job, trigger_kind: "initial", state: "failed", agent_outcome: "workspace_recovery_failed")
    run.create_run_failure_classification!(
      classification: "workspace_recovery_failed", retryable: true, confidence: 1.0,
      reason: "workspace could not be reconstructed", classified_at: Time.current
    )

    expect(described_class.failed_step_for(workflow)).to eq(review)
    expect(described_class.fresh_workflow_required_for?(review)).to be(true)
  end

  it "resumes a failed merge_train_reconcile step in place instead of rebuilding the whole train" do
    job = Factories.job_record(state: "implemented", landing_failure_reason: "merge_train workflow failed")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => 999 })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(workflow: workflow, kind: "merge_train_reconcile", position: 3)
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow, parent_session_id: "sess_123", prompt: "resume please")

    expect(result).to be_success
    expect(result.workflow).to eq(workflow)
    expect(result.step).to eq(failed_step)
    expect(workflow.reload).to be_running
    expect(failed_step.reload).to be_queued
    expect(result.run.parent_session_id).to eq("sess_123")
    expect(result.run.prompt).to eq("resume please")
    expect(job.reload.landing_failure_reason).to be_nil
  end

  # Remediation::Resolver tier 1: a runtime patch on one step instance.
  # MergeTrainFailureHandler writes it when it preserves an assembled train, so
  # the relaunch resumes that workflow rather than asking the dispatcher for a
  # replacement train -- which it would refuse to build while this one is still
  # active.
  it "honors a step remediation override that resumes a merge-train step the policy would rebuild" do
    job = Factories.job_record(state: "implemented")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => 999 })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(
      workflow: workflow, kind: "merge_train_land", position: 5,
      details: { "remediation" => "resume_step" }
    )
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.workflow).to eq(workflow)
    expect(result.step).to eq(failed_step)
    expect(MergeTrain.count).to eq(0)
  end

  # The override is a patch for one retry, not a standing policy. Reopening a
  # step does not clear its details, so an override left behind would quietly
  # govern a later, unrelated failure of the same step -- long after the
  # assembly it was protecting had gone stale.
  it "consumes a step remediation override so it governs only that one retry" do
    job = Factories.job_record(state: "implemented")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => 999 })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed_step = Step.create!(
      workflow: workflow, kind: "merge_train_land", position: 5,
      details: { "remediation" => "resume_step", "failure_code" => "something_else" }
    )
    failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    described_class.call(workflow: workflow)

    expect(failed_step.reload.details).not_to have_key("remediation")
    expect(failed_step.details["failure_code"]).to eq("something_else")
  end

  %w[merge_train_build merge_train_land].each do |failed_step_kind|
    it "rebuilds a failed merge-train instead of retrying the old #{failed_step_kind} step in place" do
      user = Factories.user(github_token: "ghp_test")
      repository = Factories.repository(user: user, auto_merge_enabled: true)
      epic = Factories.epic(user: user, repository: repository, state: "in_progress")
      job = Factories.job_record(
        user: user,
        repository: repository,
        epic: epic,
        state: "approved",
        pr_number: 321,
        branch_name: "syrus/issue-321"
      )
      train = MergeTrain.create!(
        epic: epic,
        repository: repository,
        base_branch: "master",
        state: "failed",
        failure_reason: "merge_train failed",
        finished_at: 1.minute.ago
      )
      MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
      workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
      workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
      failed_step = Step.create!(workflow: workflow, kind: failed_step_kind, position: 5)
      failed_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      allow(StepDispatcher).to receive(:start_workflow) do |new_workflow|
        new_workflow.first_step.runs.create!(
          job: new_workflow.job,
          trigger_kind: new_workflow.trigger_kind,
          agent_provider: new_workflow.agent_provider
        )
      end

      result = described_class.call(workflow: workflow)

      expect(result).to be_success
      expect(result.workflow).not_to eq(workflow)
      expect(result.workflow.trigger_kind).to eq("merge_train")
      expect(result.step.kind).to eq("merge_train_assemble")
      expect(result.run.step).to eq(result.step)
      expect(workflow.reload).to be_failed
      expect(failed_step.reload).to be_failed
      expect(failed_step.runs).to be_empty
      expect(job.reload).to be_landing
    end
  end

  # Production: the reconciler planned rebuild_merge_train for a failed train
  # every pass for eight hours, and every attempt was refused with "No failed
  # step to retry." The failed Steps were superseded loop iterations, so the
  # failed-step lookup found nothing, but the planner had already decided the
  # unit is rebuilt. The repair now asks for the rebuild directly.
  it "rebuilds a failed merge train on request even when no retryable failed Step is left" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, auto_merge_enabled: true)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    job = Factories.job_record(user: user, repository: repository, epic: epic, state: "approved",
                               pr_number: 321, branch_name: "syrus/issue-321")
    train = MergeTrain.create!(epic: epic, repository: repository, base_branch: "master", state: "failed",
                               failure_reason: "merge_train failed", finished_at: 1.minute.ago)
    MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    superseded = Step.create!(workflow: workflow, kind: "grader_collect", position: 5, loop_id: "grade", iteration: 1,
                              details: { Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true })
    superseded.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    allow(StepDispatcher).to receive(:start_workflow) do |new_workflow|
      new_workflow.first_step.runs.create!(job: new_workflow.job, trigger_kind: new_workflow.trigger_kind,
                                           agent_provider: new_workflow.agent_provider)
    end

    expect(described_class.call(workflow: workflow).error).to eq("No failed step to retry.")

    result = described_class.call(workflow: workflow, rebuild_unit: true)

    expect(result).to be_success
    expect(result.workflow).not_to eq(workflow)
    expect(result.workflow.trigger_kind).to eq("merge_train")
  end

  it "recovers and re-approves failed members from the old merge-train before rebuilding" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, auto_merge_enabled: true)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      state: "failed",
      pr_number: 321,
      branch_name: "syrus/issue-321",
      approved_at: nil,
      approved_via: "operator",
      landing_failure_reason: "merge_train failed"
    )
    train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_reason: "merge_train failed",
      finished_at: 1.minute.ago
    )
    MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    land_step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 5)
    land_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    allow(StepDispatcher).to receive(:start_workflow) do |new_workflow|
      new_workflow.first_step.runs.create!(
        job: new_workflow.job,
        trigger_kind: new_workflow.trigger_kind,
        agent_provider: new_workflow.agent_provider
      )
    end

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.workflow).not_to eq(workflow)
    expect(result.workflow.trigger_kind).to eq("merge_train")
    expect(job.reload).to be_landing
    expect(job.approved_at).to be_present
    expect(job.approved_via).to eq("operator")
    expect(job.landing_failure_reason).to be_nil
  end

  it "rebuilds a failed bundle-backed merge-train without routing through Epic recovery" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, auto_merge_enabled: true)
    Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
    jobs = [
      Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        state: "failed",
        priority: "medium",
        pr_number: 401,
        branch_name: "syrus/issue-401",
        landing_failure_reason: "merge_train failed"
      ),
      Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        state: "failed",
        priority: "medium",
        pr_number: 402,
        branch_name: "syrus/issue-402",
        landing_failure_reason: "merge_train failed"
      )
    ]
    train = MergeTrain.create!(
      repository: repository,
      base_branch: "master",
      priority: "medium",
      state: "failed",
      failure_reason: "merge_train failed",
      finished_at: 1.minute.ago
    )
    jobs.each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index, state: "failed") }
    workflow = Workflow.create!(job: jobs.last, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    build_step = Step.create!(workflow: workflow, kind: "merge_train_build", position: 5)
    build_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    allow(StepDispatcher).to receive(:start_workflow) do |new_workflow|
      new_workflow.first_step.runs.create!(
        job: new_workflow.job,
        trigger_kind: new_workflow.trigger_kind,
        agent_provider: new_workflow.agent_provider
      )
    end

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.workflow).not_to eq(workflow)
    expect(result.workflow.trigger_kind).to eq("merge_train")
    expect(result.workflow.work_unit.kind).to eq("job_bundle")
    expect(result.step.kind).to eq("merge_train_assemble")
    expect(jobs.map(&:reload)).to all(be_landing)
    expect(jobs.map(&:approved_at)).to all(be_present)
    expect(jobs.map(&:landing_failure_reason)).to all(be_nil)
  end

  it "rebuilds a terminal bundle train instead of resuming final fix in the poisoned workflow" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, auto_merge_enabled: true)
    Feature.create!(slug: "epicless_job_bundling", category: "Labs", name: "Epicless Job bundling", enabled: true)
    jobs = [
      Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        state: "implemented",
        priority: "medium",
        pr_number: 501,
        branch_name: "syrus/issue-501",
        approved_at: 10.minutes.ago,
        approved_via: "operator",
        landing_failure_reason: MergeTrain::STALE_RUNTIME_FAILURE_REASON
      ),
      Factories.job_record(
        user: user,
        repository: repository,
        epic: nil,
        state: "landing",
        priority: "medium",
        pr_number: 502,
        branch_name: "syrus/issue-502",
        approved_at: 10.minutes.ago,
        approved_via: "operator",
        landing_failure_reason: MergeTrain::STALE_RUNTIME_FAILURE_REASON
      )
    ]
    train = MergeTrain.create!(
      repository: repository,
      base_branch: "master",
      priority: "medium",
      state: "failed",
      failure_reason: MergeTrain::STALE_RUNTIME_FAILURE_REASON,
      finished_at: 1.minute.ago
    )
    jobs.each_with_index { |job, index| MergeTrainMember.create!(merge_train: train, job: job, position: index, state: "failed") }
    workflow = Workflow.create!(job: jobs.last, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    final_fix = Step.create!(workflow: workflow, kind: "landing_fix", position: 9)
    final_fix.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
    old_unit = attach_work_unit(workflow, state: "running", kind: "job_bundle", member_jobs: jobs)

    allow(StepDispatcher).to receive(:start_workflow) do |new_workflow|
      new_workflow.first_step.runs.create!(
        job: new_workflow.job,
        trigger_kind: new_workflow.trigger_kind,
        agent_provider: new_workflow.agent_provider
      )
    end

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(result.workflow).not_to eq(workflow)
    expect(result.workflow.trigger_kind).to eq("merge_train")
    expect(result.workflow.work_unit.kind).to eq("job_bundle")
    expect(result.step.kind).to eq("merge_train_assemble")
    expect(final_fix.reload).to be_failed
    expect(old_unit.reload).to be_failed
    expect(old_unit.work_unit_locks.active).to be_empty
    expect(jobs.map(&:reload)).to all(be_landing)
    expect(jobs.map(&:approved_at)).to all(be_present)
    expect(jobs.map(&:landing_failure_reason)).to all(be_nil)
  end

  it "explains why a failed merge-train cannot be rebuilt" do
    user = Factories.user(github_token: "ghp_test")
    repository = Factories.repository(user: user, auto_merge_enabled: true)
    epic = Factories.epic(user: user, repository: repository, state: "in_progress")
    job = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      state: "implemented",
      pr_number: 321,
      branch_name: "syrus/issue-321"
    )
    blocker = Factories.job_record(
      user: user,
      repository: repository,
      epic: epic,
      state: "implemented",
      pr_number: nil,
      branch_name: "syrus/issue-322"
    )
    train = MergeTrain.create!(
      epic: epic,
      repository: repository,
      base_branch: "master",
      state: "failed",
      failure_reason: "merge_train: missing built base SHA; rebuild required",
      finished_at: 1.minute.ago
    )
    MergeTrainMember.create!(merge_train: train, job: job, position: 0, state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => train.id })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    land_step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 5)
    land_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)


    result = described_class.call(workflow: workflow)

    expect(result).not_to be_success
    expect(job.reload).to be_approved
    expect(result.error).to eq("Epic is not ready for a merge-train rebuild: child Jobs without a PR: #{blocker.slug}.")
  end

  it "directs the operator to admin escalation instead of Start Over when the merge train record is missing" do
    job = Factories.job_record(state: "implemented")
    workflow = Workflow.create!(job: job, trigger_kind: "merge_train", artifacts: { "merge_train_id" => 999_999 })
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    land_step = Step.create!(workflow: workflow, kind: "merge_train_land", position: 5)
    land_step.update_columns(state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)

    result = described_class.call(workflow: workflow)

    expect(result).not_to be_success
    expect(result.error).to eq("Merge train record not found - contact an admin or operator to rebuild the merge train.")
    expect(result.error).not_to include("Start over")
  end

  (Workflow::LANDING_TRIGGER_KINDS - [ "merge_train" ]).each do |trigger_kind|
    it "clears landing_failure_reason on the job when retrying a failed #{trigger_kind} step" do
      job = Factories.job_record(state: "implemented", landing_failure_reason: "#{trigger_kind} workflow failed")
      workflow = Workflow.create!(job: job, trigger_kind: trigger_kind)
      workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
      step = Step.create!(workflow: workflow, kind: "grader_collect", position: 1)
      step.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)

      result = described_class.call(workflow: workflow)

      expect(result).to be_success
      expect(job.reload.landing_failure_reason).to be_nil
    end
  end

  it "does not clear landing_failure_reason when retrying a non-landing workflow step" do
    job = Factories.job_record(state: "failed", landing_failure_reason: "old landing failure")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    step = Step.create!(workflow: workflow, kind: "pr_open", position: 1)
    step.update_columns(state: "failed", started_at: 9.minutes.ago, finished_at: 8.minutes.ago)

    result = described_class.call(workflow: workflow)

    expect(result).to be_success
    expect(job.reload.landing_failure_reason).to eq("old landing failure")
  end

  it "keeps grader output in the side table when reviving a cancelled step" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job: job, trigger_kind: "initial")
    step = Step.create!(
      workflow: workflow, kind: "grader_collect", position: 3, state: "cancelled",
      details: { "output" => "grader log", "cancelled_reason" => "x", "name" => "n" }
    )

    workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago)
    failed = Step.create!(workflow: workflow, kind: "prepare", position: 2, state: "failed", next_step: step)
    expect(described_class.call(workflow: workflow, failed_step: failed)).to be_success

    reloaded = Step.find(step.id)
    expect(reloaded).to be_queued
    expect(reloaded.inline_details).to eq("name" => "n")
    expect(reloaded.details).to eq("name" => "n", "output" => "grader log")
  end

  describe "placement on retry" do
    let_it_be(:user) { Factories.user }
    let_it_be(:repository) { Factories.repository(user: user) }
    let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "failed", branch_name: "syrus/direct-1") }
    let(:linux_default) { { planned_execution_source: "defaulted", planned_execution_capabilities: { "os" => [ "linux" ] } } }
    let(:macos_yml) { "project:\n  label: iOS App\n  capabilities:\n    os: macos\nprepare:\n  - brew install xcodegen\n" }

    def failed_workflow(steps:)
      job.update_columns(linux_default)
      workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback")
      workflow.update_columns(state: "failed", started_at: 10.minutes.ago, finished_at: 1.minute.ago, **linux_default)
      steps.each_with_index do |(kind, state), index|
        Step.create!(workflow: workflow, kind: kind, position: index + 1)
          .update_columns(state: state, started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
      end
      workflow
    end

    # Regression: a follow-up Workflow was planned on the Linux default before
    # the Job's branch declared macOS. Every retry reused that placement, so
    # its prepare ran `brew` on Linux and failed the same way each time.
    it "plans again from the declared .syrus.yml when the defaulted Workflow never got past prepare" do
      stub_repository_content(repository, files: {})
      stub_repository_content(repository, ref: "syrus/direct-1", files: { ".syrus.yml" => macos_yml })
      workflow = failed_workflow(steps: [ [ "prepare", "failed" ] ])

      result = described_class.call(workflow: workflow)

      expect(result).to be_success
      expect(workflow.reload.planned_execution_json).to include("capabilities" => { "os" => [ "macos" ] }, "source" => "inferred")
      expect(job.reload.planned_execution_json["capabilities"]).to eq("os" => [ "macos" ])
    end

    it "keeps the placement of a Workflow that has already done work on its worker" do
      stub_repository_content(repository, files: {})
      stub_repository_content(repository, ref: "syrus/direct-1", files: { ".syrus.yml" => macos_yml })
      workflow = failed_workflow(steps: [ [ "prepare", "succeeded" ], [ "implement", "failed" ] ])

      expect(described_class.call(workflow: workflow)).to be_success
      expect(workflow.reload.planned_execution_json["capabilities"]).to eq("os" => [ "linux" ])
    end

    it "never replaces a declared placement" do
      stub_repository_content(repository, files: {})
      stub_repository_content(repository, ref: "syrus/direct-1", files: { ".syrus.yml" => macos_yml })
      workflow = failed_workflow(steps: [ [ "prepare", "failed" ] ])
      workflow.update_columns(planned_execution_source: "explicit", planned_execution_capabilities: { "os" => [ "linux" ] })

      expect(described_class.call(workflow: workflow)).to be_success
      expect(workflow.reload.planned_execution_json).to include("capabilities" => { "os" => [ "linux" ] }, "source" => "explicit")
    end

    it "stays on the default when nothing declares a platform" do
      stub_repository_content(repository, files: {})
      workflow = failed_workflow(steps: [ [ "prepare", "failed" ] ])

      expect(described_class.call(workflow: workflow)).to be_success
      expect(workflow.reload.planned_execution_json).to include("capabilities" => { "os" => [ "linux" ] }, "source" => "defaulted")
    end
  end
end
