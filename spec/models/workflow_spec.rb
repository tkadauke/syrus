require "rails_helper"

RSpec.describe Workflow, :ci_only do
  include ActiveJob::TestHelper

  let(:job) { Factories.job_with_run }

  def build_wf(**overrides)
    described_class.new({ job: job, trigger_kind: "initial" }.merge(overrides))
  end

  # Regression: the check selected every looped Step with ORDER BY position.
  # With loop_id in the WHERE no index serves that order, so MySQL filesorted
  # whole steps rows and the reconciler raised `Out of sort memory` each pass.
  describe "#uncleared_retry_until_barrier?" do
    it "judges each loop by its latest barrier without sorting whole step rows" do
      workflow = Workflow.create!(job: job, trigger_kind: "initial", state: "running")
      workflow.steps.create!(kind: "grader_collect", position: 1, state: "failed", loop_id: "loop-a", iteration: 1)
      workflow.steps.create!(kind: "grader_collect", position: 3, state: "succeeded", loop_id: "loop-a", iteration: 2)
      workflow.steps.create!(kind: "grader_collect", position: 5, state: "failed", loop_id: "loop-b", iteration: 1)

      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
      begin
        @result = workflow.reload.uncleared_retry_until_barrier?
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(@result).to be(true)
      expect(statements.select { |sql| sql.match?(/select\s+[`"]?steps[`"]?\.\*/i) && sql.match?(/\border by\b/i) }).to be_empty

      workflow.steps.find_by!(loop_id: "loop-b").update!(state: "succeeded")
      expect(workflow.reload.uncleared_retry_until_barrier?).to be(false)
    end
  end

  describe "#terminal_descendant_outcome" do
    it "rejects a succeeded tail after a failed Step whose kind cannot advance" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "failed")
      Step.create!(workflow: workflow, kind: "push", position: 2, state: "succeeded")

      expect(workflow.terminal_descendant_outcome).to eq(:failed)
    end

    it "allows a succeeded tail after a failed Step whose kind advances on failure" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "grader", position: 1, state: "failed")
      Step.create!(workflow: workflow, kind: "grader_collect", position: 2, state: "succeeded", loop_id: "grade")

      expect(workflow.terminal_descendant_outcome).to eq(:succeeded)
    end

    it "allows a succeeded tail after a failure handled by a Try branch" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "pr_open", position: 1, state: "failed",
        details: { "try_branch_expanded" => true })
      Step.create!(workflow: workflow, kind: "push", position: 2, state: "succeeded")

      expect(workflow.terminal_descendant_outcome).to eq(:succeeded)
    end

    it "treats an advancing skipped tail as successful" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "post_implementation_review", position: 1, state: "skipped")

      expect(workflow.terminal_descendant_outcome).to eq(:succeeded)
    end

    it "ignores non-advancing skipped tail steps after a success" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      Step.create!(workflow: workflow, kind: "pr_open", position: 2, state: "skipped")

      expect(workflow.terminal_descendant_outcome).to eq(:succeeded)
    end
  end

  def attach_work_unit(workflow, member_jobs:, kind: workflow.trigger_kind, state: "running")
    primary = member_jobs.first
    intent = WorkIntent.create!(
      kind: kind,
      state: "requested",
      repository: primary.repository,
      scope_type: primary.epic_id.present? ? "epic" : "job",
      scope_id: primary.epic_id.presence || primary.id,
      actor: primary.user,
      source_type: "spec"
    )
    unit = WorkUnit.create!(
      work_intent: intent,
      kind: kind,
      state: state,
      repository: primary.repository,
      scope_type: intent.scope_type,
      scope_id: intent.scope_id,
      workflow: workflow
    )
    member_jobs.each_with_index do |member_job, index|
      unit.work_unit_members.create!(job: member_job, role: index.zero? ? "primary" : "member")
    end
    unit
  end

  describe "validations" do
    it "is valid with a known trigger_kind" do
      expect(build_wf(trigger_kind: "initial")).to be_valid
    end

    it "rejects unknown trigger_kind" do
      expect(build_wf(trigger_kind: "rumour")).not_to be_valid
    end

    it "rejects unknown agent_provider" do
      expect(build_wf(agent_provider: "oracle")).not_to be_valid
    end

    it "requires a job" do
      expect(build_wf(job: nil)).not_to be_valid
    end

    it "rejects new workflows for closed jobs" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "operator_cancelled")

      workflow = build_wf

      expect(workflow).not_to be_valid
      expect(workflow.errors).to have_key(:job)
    end

    it "rejects a deploy workflow for a closed job with no landed_sha" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "operator_cancelled", landed_sha: nil)

      workflow = build_wf(trigger_kind: "deploy")

      expect(workflow).not_to be_valid
      expect(workflow.errors).to have_key(:job)
    end

    it "allows a deploy workflow for a closed job that landed (redeploy)" do
      job.update_columns(state: "closed", finished_at: Time.current, closure_reason: "pr_merged", landed_sha: "abc123")

      workflow = build_wf(trigger_kind: "deploy")

      expect(workflow).to be_valid
    end

    it "defaults the execution owner from the job" do
      workflow = described_class.create!(job: job, trigger_kind: "initial")

      expect(workflow.user).to eq(job.user)
    end

    it "keeps retry runs on the workflow pinned provider" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", agent_provider: "claude")
      step = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "queued")
      job.update!(job_provider_setting: "codex")

      run = StepDispatcher.create_run_and_enqueue(step, workflow)

      expect(run.agent_provider).to eq("claude")
    end

    it "rejects an execution owner from another user's job" do
      other_user = Factories.user
      workflow = build_wf(user: other_user)

      expect(workflow).not_to be_valid
      expect(workflow.errors).to have_key(:user)
    end

    it "allows the effective owner to own a workflow execution" do
      owner = Factories.user
      job.update!(owner_user: owner)

      expect(build_wf(user: owner)).to be_valid
    end

    it "defaults priority to medium" do
      workflow = described_class.create!(job: job, trigger_kind: "initial")

      expect(workflow.priority).to eq("medium")
    end

    it "is valid with any known priority" do
      Workflow::PRIORITIES.each do |p|
        expect(build_wf(priority: p)).to be_valid, "expected #{p} to be valid"
      end
    end

    it "rejects unknown priority values" do
      workflow = build_wf(priority: "critical")

      expect(workflow).not_to be_valid
      expect(workflow.errors[:priority]).to be_present
    end
  end

  describe "#active_descendants?" do
    it "treats an active Step with only terminal Runs as no longer active" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running")
      Run.create!(job: job, step: step, trigger_kind: "initial", state: "succeeded")

      expect(workflow.active_descendants?).to be(false)
      expect(workflow.live_descendants?).to be(false)
    end

    it "still treats an active Run on a terminal Step as active work" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "succeeded")
      Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")

      expect(workflow.active_descendants?).to be(true)
      expect(workflow.live_descendants?).to be(true)
    end

    it "cancels a stale active Step whose latest Run is terminal" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "failed")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running")
      Run.create!(job: job, step: step, trigger_kind: "initial", state: "failed")

      workflow.cancel_active_descendants!

      expect(step.reload).to be_cancelled
      expect(workflow.projected_active_step_ids).to be_empty
    end

    it "runs commit propagation when cancelling an active Run" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "failed")
      step = Step.create!(workflow: workflow, kind: "grader", position: 0, state: "running")
      run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")

      process = SpawnedProcess.create!(
        run: run, workflow: workflow, kind: "grader", command: "bin/rspec-ci",
        hostname: "worker-1", started_at: 1.minute.ago
      )

      WorkflowActivity.synchronously { workflow.cancel_active_descendants! }

      expect(process.reload.kill_requested_at).to be_present
      expect(RunResourceSummary.exists?(run: run)).to be(true)
      expect(WorkflowActivityEvent.exists?(run_id: run.id, event_type: "run_finished")).to be(true)
      expect(run.reload).to be_cancelled
      expect(run.finished_at).to be_present
    end

    it "preserves metadata written after terminal cleanup selected an active Step" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "failed")
      step = Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 0,
        state: "queued",
        loop_id: "old-loop",
        details: { "selected_by_cleanup" => true }
      )
      stale_step = Step.find(step.id)
      step.update!(details: step.details.merge(
        Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true,
        "superseded_by_manual_grade_loop_restart" => true
      ))

      workflow.cancel_active_descendants!(reason: "cancel_terminal_workflow_active_descendants", step_scope: [ stale_step ])

      expect(step.reload).to be_cancelled
      expect(step.details).to include(
        "selected_by_cleanup" => true,
        Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true,
        "superseded_by_manual_grade_loop_restart" => true,
        "cancelled_by" => "terminal_workflow_cleanup"
      )
      expect(workflow).not_to be_uncleared_retry_until_barrier
    end

    it "preserves a failed publication Step while cancelling its unused retry and downstream tail" do
      job.update!(state: "failed")
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "failed")
      publication = Step.create!(workflow: workflow, kind: "pr_open", position: 1, state: "queued")
      failed_run = Run.create!(job: job, step: publication, trigger_kind: "initial", state: "failed")
      unused_retry = Run.create!(job: job, step: publication, trigger_kind: "initial", state: "queued")
      downstream = Step.create!(workflow: workflow, kind: "push", position: 2, state: "queued")

      workflow.cancel_active_descendants!(reason: "cancel_terminal_workflow_active_descendants")

      expect(failed_run.reload).to be_failed
      expect(unused_retry.reload).to be_cancelled
      expect(publication.reload).to be_failed
      expect(publication.failure_problem.evidence).to include(reason: "publication_failure_preserved_during_cleanup")
      expect(downstream.reload).to be_cancelled
      expect(workflow.reload).to be_failed
      expect(job.reload).to be_failed
    end

    it "does not turn publication cleanup for another reason into a Step failure" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "failed")
      publication = Step.create!(workflow: workflow, kind: "pr_open", position: 1, state: "queued")
      Run.create!(job: job, step: publication, trigger_kind: "initial", state: "failed")
      Run.create!(job: job, step: publication, trigger_kind: "initial", state: "queued")

      workflow.cancel_active_descendants!(reason: "workspace_recovery_failed")

      expect(publication.reload).to be_cancelled
    end
  end

  describe "Job lifecycle propagation" do
    it "ignores newer unowned Workflow rows when deciding whether a failure is superseded" do
      target = Factories.job_record(issue_number: 93, issue_title: "Unowned retry", state: "running")
      workflow = described_class.create!(job: target, trigger_kind: "initial", state: "running", created_at: 2.minutes.ago)
      described_class.create!(job: target, trigger_kind: "retry", state: "queued", created_at: 1.minute.ago)

      workflow.fail!

      expect(target.reload).to be_failed
    end

    it "treats newer WorkUnit-owned Workflow rows as active superseding work" do
      target = Factories.job_record(issue_number: 94, issue_title: "Owned retry", state: "running")
      workflow = described_class.create!(job: target, trigger_kind: "initial", state: "running", created_at: 2.minutes.ago)
      newer = described_class.create!(job: target, trigger_kind: "retry", state: "queued", created_at: 1.minute.ago)
      attach_work_unit(newer, member_jobs: [ target ], kind: "retry", state: "queued")

      workflow.fail!

      expect(target.reload).to be_running
    end
  end

  describe "#current_step" do
    it "uses an active Run to find the current Step when persisted Step state drifted terminal" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      stale_terminal = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "succeeded")
      queued = Step.create!(workflow: workflow, kind: "summarize", position: 1, state: "queued")
      Run.create!(job: job, step: stale_terminal, trigger_kind: "initial", state: "running")

      expect(workflow.current_step).to eq(stale_terminal)
      expect(workflow.current_step).not_to eq(queued)
    end

    it "skips a persisted running Step whose latest Run is terminal" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      stale_running = Step.create!(workflow: workflow, kind: "implement", position: 0, state: "running")
      queued = Step.create!(workflow: workflow, kind: "summarize", position: 1, state: "queued")
      Run.create!(job: job, step: stale_running, trigger_kind: "initial", state: "succeeded")

      expect(workflow.current_step).to eq(queued)
    end
  end

  describe "#current_iteration" do
    it "uses projected active Step state for loop iteration" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      step = Step.create!(
        workflow: workflow,
        kind: "implement",
        position: 0,
        state: "succeeded",
        loop_id: "grade-loop",
        iteration: 2
      )
      Run.create!(job: job, step: step, trigger_kind: "initial", state: "running")

      expect(workflow.current_iteration).to eq(2)
    end
  end

  describe "#uncleared_retry_until_barrier?" do
    it "finds the latest non-superseded barrier per loop without sorting in MySQL" do
      workflow = described_class.create!(job: job, trigger_kind: "initial", state: "running")
      Step.create!(workflow: workflow, kind: "grader_collect", position: 1, loop_id: "loop-a", state: "failed")
      Step.create!(workflow: workflow, kind: "grader_collect", position: 2, loop_id: "loop-a", state: "succeeded")
      Step.create!(workflow: workflow, kind: "grader_collect", position: 2, loop_id: "loop-b", state: "succeeded")
      Step.create!(
        workflow: workflow,
        kind: "grader_collect",
        position: 3,
        loop_id: "loop-b",
        state: "failed",
        details: { Step::RETRY_UNTIL_BARRIER_SUPERSEDED_DETAIL_KEY => true }
      )
      statements = []
      subscriber = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/FROM [`\"]steps[`\"]/i) }

      result = ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        workflow.uncleared_retry_until_barrier?
      end

      expect(result).to be(false)
      expect(statements).to be_present
      expect(statements).to all(satisfy { |sql| sql.exclude?("ORDER BY") })
    end
  end

  describe "#landing_workflow?" do
    it "treats every trigger that owns landing state as a landing workflow" do
      expect(described_class::LANDING_TRIGGER_KINDS).to contain_exactly(*WorkDefinitions.landing_workflow_kinds)

      WorkDefinitions.landing_workflow_kinds.each do |trigger_kind|
        expect(build_wf(trigger_kind: trigger_kind)).to be_landing_workflow
      end
    end
  end

  describe "#infrastructure_workflow?" do
    it "uses the WorkDefinition lifecycle ownership policy" do
      lifecycle_owner_kinds = WorkDefinitions.lifecycle_managed_workflow_kinds

      lifecycle_owner_kinds.each do |trigger_kind|
        expect(build_wf(trigger_kind: trigger_kind)).to be_infrastructure_workflow
      end
      expect(build_wf(trigger_kind: "initial")).not_to be_infrastructure_workflow
    end
  end

  describe "workspace cleanup on failure" do
    def failing_workflow(trigger_kind)
      described_class.create!(job: job, trigger_kind: trigger_kind, state: "running", started_at: 5.minutes.ago).tap do |wf|
        Step.create!(workflow: wf, kind: "implement", position: 0, state: "failed")
      end
    end

    # Production: a main-branch repair's implement step failed on a provider
    # outage, its workspace was deleted at once, and the automatic resume had
    # to start a fresh workflow that re-ran the whole preflight.
    it "keeps the workspace of an infrastructure workflow that resumes failed steps" do
      wf = failing_workflow("main_branch_repair")

      wf.fail!
      wf.save!

      expect(wf.reload.cleaned_up_at).to be_nil
      expect(wf).to be_resumes_failed_steps
    end

    it "still frees the workspace of an infrastructure workflow nobody resumes" do
      wf = failing_workflow("main_grader")

      wf.fail!
      wf.save!

      expect(wf.reload.cleaned_up_at).to be_present
    end
  end

  describe "AASM state machine" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }

    it "starts queued" do
      expect(wf.state).to eq("queued")
    end

    it "transitions queued → running with started_at" do
      freeze_time do
        wf.start!
        wf.save!
        expect(wf).to be_running
        expect(wf.started_at).to eq(Time.current)
      end
    end

    it "transitions running → succeeded with finished_at" do
      wf.start!
      freeze_time do
        wf.succeed!
        wf.save!
        expect(wf).to be_succeeded
        expect(wf.finished_at).to eq(Time.current)
      end
    end

    it "transitions running → failed with finished_at" do
      wf.start!
      wf.fail!
      wf.save!
      expect(wf).to be_failed
      expect(wf.finished_at).to be_present
    end

    it "cancels older active retry workflows after a newer workflow publishes the same PR branch" do
      job.update!(state: "implemented", pr_number: 77, branch_name: "syrus/direct-#{job.id}")
      older = described_class.create!(
        job: job,
        trigger_kind: "retry",
        state: "queued",
        artifacts: { "publication_branch" => job.branch_name }
      )
      Step.create!(workflow: older, kind: "implement", position: 0)
      attach_work_unit(older, member_jobs: [ job ], kind: "retry", state: "queued")
      newer = described_class.create!(
        job: job,
        trigger_kind: "retry",
        state: "running",
        started_at: 1.minute.ago,
        artifacts: { "publication_branch" => job.branch_name }
      )

      newer.succeed!
      newer.save!

      expect(older.reload).to be_cancelled
      expect(older.artifact("retry_cancelled_reason")).to eq("superseded")
      expect(older.artifact("superseded_by_workflow_id")).to eq(newer.id)
    end
  end

  describe "feedback addressed watermark" do
    it "records the newest feedback comment time when a pr_comment workflow succeeds" do
      older = Time.parse("2026-05-02 05:00:00 UTC")
      newer = Time.parse("2026-05-02 05:05:00 UTC")
      wf = described_class.create!(
        job: job,
        trigger_kind: "pr_comment",
        artifacts: {
          "pr_comments" => [
            { "body" => "first", "created_at" => older.iso8601 },
            { "body" => "second", "created_at" => newer.iso8601 }
          ]
        }
      )

      wf.start!
      wf.succeed!
      wf.save!

      expect(job.reload.last_feedback_addressed_at.utc).to be_within(1.second).of(newer)
    end

    it "does not move the addressed watermark for failed pr_comment workflows" do
      wf = described_class.create!(
        job: job,
        trigger_kind: "pr_comment",
        artifacts: {
          "pr_comments" => [
            { "body" => "still broken", "created_at" => Time.parse("2026-05-02 05:00:00 UTC").iso8601 }
          ]
        }
      )

      wf.start!
      wf.fail!
      wf.save!

      expect(job.reload.last_feedback_addressed_at).to be_nil
    end
  end

  describe "#cancel cascades to active descendants" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "ci_failure") }

    it "cancels every still-queued Step and any active Runs on them" do
      done_step    = Step.create!(workflow: wf, kind: "prepare",         position: 0, state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      stuck_step_1 = Step.create!(workflow: wf, kind: "summarize_amend", position: 1)  # queued
      stuck_step_2 = Step.create!(workflow: wf, kind: "push",            position: 2)  # queued

      done_run     = Run.create!(job: job, step: done_step, trigger_kind: "ci_failure", state: "succeeded")
      stuck_run    = Run.create!(job: job, step: stuck_step_1, trigger_kind: "ci_failure")  # queued

      wf.start!
      wf.cancel!
      wf.save!

      expect(wf).to be_cancelled
      expect(stuck_step_1.reload.state).to eq("cancelled")
      expect(stuck_step_2.reload.state).to eq("cancelled")
      expect(stuck_run.reload.state).to    eq("cancelled")

      # Already-terminal records are left alone.
      expect(done_step.reload.state).to eq("succeeded")
      expect(done_run.reload.state).to  eq("succeeded")
    end

    it "requests termination for live spawned processes before cancelling active descendants" do
      step = Step.create!(workflow: wf, kind: "grader", position: 0, state: "running")
      run = Run.create!(job: job, step: step, trigger_kind: "ci_failure", state: "running")
      process = SpawnedProcess.create!(
        run: run,
        workflow: wf,
        kind: "grader",
        command: "bin/rspec-ci",
        hostname: "worker-1",
        started_at: 1.minute.ago
      )

      wf.start!
      wf.cancel!
      wf.save!

      expect(process.reload.kill_requested_at).to be_present
    end

    it "is idempotent — cancelling again does not crash on already-cancelled descendants" do
      step = Step.create!(workflow: wf, kind: "summarize_amend", position: 0, state: "cancelled", started_at: 1.minute.ago, finished_at: Time.current)
      wf.start!
      wf.cancel!
      wf.save!
      expect(step.reload.state).to eq("cancelled")
    end
  end

  describe "#cleanup_workspace!" do
    it "defers cleanup while a descendant Run is still active" do
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "running", started_at: 1.minute.ago)
      step.runs.create!(
        job: job,
        trigger_kind: "initial",
        state: "running",
        started_at: 1.minute.ago,
        last_heartbeat_at: Time.current
      )

      expect(wf.cleanup_workspace!).to eq(false)

      expect(wf.reload.cleaned_up_at).to be_nil
    end

    it "defers cleanup while a spawned process from a terminal run is still active" do
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      run = step.runs.create!(
        job: job,
        trigger_kind: "initial",
        state: "succeeded",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      SpawnedProcess.create!(
        kind: "agent",
        command: "codex exec",
        hostname: "worker-a",
        started_at: 2.minutes.ago,
        run: run,
        workflow: wf
      )

      expect(wf.cleanup_workspace!).to eq(false)

      expect(wf.reload.cleaned_up_at).to be_nil
    end

    it "reports deferred cleanup when the workspace helper sees a late active descendant" do
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "succeeded", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      allow(WorkflowWorkspace).to receive(:cleanup_for).and_call_original
      allow(WorkflowWorkspace).to receive(:cleanup_for).with(wf, any_args).and_return(false)

      expect(wf.cleanup_workspace!).to eq(false)

      expect(WorkflowWorkspace).to have_received(:cleanup_for).with(wf, any_args).at_least(:once)
      expect(wf.reload.cleaned_up_at).to be_nil
    end

    it "allows cleanup of a terminal workflow with only queued retry-tail Steps" do
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      Step.create!(workflow: wf, kind: "summarize", position: 0)

      expect(wf.cleanup_workspace!).to eq(true)

      expect(wf.reload.cleaned_up_at).to be_present
    end
  end

  describe "Job state propagation (Phase 2)" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }

    it "drives :queued → :running on workflow.start! for non-auto_merge workflows" do
      wf = described_class.create!(job: job, trigger_kind: "initial")

      expect { wf.start!; wf.save! }
        .to change { job.reload.state }.from("queued").to("running")
    end

    it "drives :implemented → :running on workflow.start! for follow-up (pr_comment) workflows" do
      job.update!(state: "implemented")
      wf = described_class.create!(job: job, trigger_kind: "pr_comment")

      expect { wf.start!; wf.save! }
        .to change { job.reload.state }.from("implemented").to("running")
    end

    it "leaves Job state untouched on workflow.start! for auto_merge workflows" do
      job.update!(state: "approved")
      job.start_landing!; job.save!
      wf = described_class.create!(job: job, trigger_kind: "auto_merge")

      expect { wf.start!; wf.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("landing")
    end

    it "drives :running → :failed on workflow.fail! for non-auto_merge workflows" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("running").to("failed")
    end

    # A Workflow whose first Run fails before the Workflow starts leaves the
    # Job at :queued: propagate_start_to_job! never ran, and `mark_failed`
    # only transitions from :running, so the guard silently no-op'd. The
    # resulting Workflow-failed / Job-queued pair is invisible -- "Just failed"
    # filters on Job state, so the Job reads healthy while nothing works on it
    # and anything stacked behind it stays blocked.
    it "drives :queued → :failed when a workflow fails before it ever starts" do
      job.update!(state: "queued")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "queued")

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("queued").to("failed")
    end

    it "drives :running → :failed on workflow.cancel! for non-auto_merge workflows" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)

      expect { wf.cancel!; wf.save! }
        .to change { job.reload.state }.from("running").to("failed")
    end

    it "restores :triaging → :implemented when a rebase workflow is cancelled with 0 runs" do
      job.update!(state: "triaging")
      wf = described_class.create!(job: job, trigger_kind: "rebase")

      expect { wf.cancel!; wf.save! }
        .to change { job.reload.state }.from("triaging").to("implemented")
    end

    it "restores :triaging → :implemented when a stack_rebase workflow is cancelled with 0 runs" do
      job.update!(state: "triaging")
      wf = described_class.create!(job: job, trigger_kind: "stack_rebase")

      expect { wf.cancel!; wf.save! }
        .to change { job.reload.state }.from("triaging").to("implemented")
    end

    it "does not change job state when a rebase workflow with runs is cancelled" do
      job.update!(state: "triaging")
      wf = described_class.create!(job: job, trigger_kind: "rebase", state: "running", started_at: 1.minute.ago)
      step = Step.create!(workflow: wf, kind: "auto_rebase", position: 0, state: "running", started_at: 1.minute.ago)
      Run.create!(job: job, step: step, trigger_kind: "rebase", state: "running")

      expect { wf.cancel!; wf.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("triaging")
    end

    it "does not change job state when a rebase workflow is cancelled and job is not in triaging" do
      job.update!(state: "implemented")
      wf = described_class.create!(job: job, trigger_kind: "rebase")

      expect { wf.cancel!; wf.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("implemented")
    end

    it "does not let an older failed rebase workflow clobber a newer queued retry workflow" do
      job.update!(state: "running")
      old_rebase = described_class.create!(
        job: job,
        trigger_kind: "rebase",
        state: "running",
        started_at: 5.minutes.ago,
        created_at: 5.minutes.ago
      )
      retry_workflow = described_class.create!(
        job: job,
        trigger_kind: "retry",
        state: "queued",
        created_at: 1.minute.ago
      )
      attach_work_unit(retry_workflow, member_jobs: [ job ], kind: "retry", state: "queued")

      expect { old_rebase.fail!; old_rebase.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("running")
      expect(job.latest_workflow).to eq(retry_workflow)
    end

    it "does not let an older failed rebase workflow clobber a newer running retry workflow" do
      job.update!(state: "running")
      old_rebase = described_class.create!(
        job: job,
        trigger_kind: "rebase",
        state: "running",
        started_at: 5.minutes.ago,
        created_at: 5.minutes.ago
      )
      retry_workflow = described_class.create!(
        job: job,
        trigger_kind: "retry",
        state: "running",
        started_at: 1.minute.ago,
        created_at: 1.minute.ago
      )
      attach_work_unit(retry_workflow, member_jobs: [ job ], kind: "retry", state: "running")

      expect { old_rebase.fail!; old_rebase.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("running")
      expect(job.latest_workflow).to eq(retry_workflow)
    end

    it "closes the Job with no_changes on workflow.fail! when the failing run has a NoChangesProduced diagnostic" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::NoChangesProduced", error_message: "agent produced no changes")

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("running").to("closed")
      expect(job.reload.closure_reason).to eq("not_needed")
    end

    it "drives :running → :failed (not :no_change_needed) for other failure types even with NoChangesProduced on a different run" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      run = Run.create!(job: job, step: step, trigger_kind: "initial", state: "failed")
      run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: "some other error")

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("running").to("failed")
    end

    # A coding handoff owns its Job's lifecycle, so generic propagation skips
    # it -- but its own after_fail hook settles the Job rather than leaving it
    # running with nothing working on it.
    it "settles the Job through the handoff's own hook when a coding_handoff workflow fails" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "coding_handoff", state: "running", started_at: 1.minute.ago)

      wf.fail!
      wf.save!

      expect(job.reload.state).not_to eq("running")
    end

    it "marks Job failed on workflow.fail! for local_mode_handoff grader failures" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "local_mode_handoff", state: "running", started_at: 1.minute.ago)
      Step.create!(workflow: wf, kind: "grader_collect", position: 0, iteration: 1, state: "failed")

      wf.fail!; wf.save!

      expect(job.reload.state).to eq("failed")
    end

    it "returns landing Jobs to implemented on workflow.fail! for auto_merge workflows" do
      job.update!(state: "landing")
      wf = described_class.create!(job: job, trigger_kind: "auto_merge", state: "running", started_at: 1.minute.ago)

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("landing").to("implemented")
      expect(job.landing_failure_reason).to eq("auto_merge workflow failed")
    end

    it "pauses landing and keeps auto_merge Jobs approved when workflow failure is infrastructure-blocked" do
      job.update!(state: "implemented")
      job.approve!(via: "github_review")
      approved_at = job.approved_at
      job.start_landing!
      job.save!
      wf = Workflows::AutoMerge.instantiate(job: job)
      wf.update!(state: "running", started_at: 1.minute.ago)
      run = wf.steps.last.runs.create!(
        job: job,
        trigger_kind: "auto_merge",
        agent_provider: wf.agent_provider,
        state: "failed"
      )
      run.create_run_diagnostic!(
        error_class: "Errno::ENOSPC",
        error_message: "No space left on device @ rb_sysopen - /home/rails/.syrus/workflows/123"
      )

      expect { wf.fail!; wf.save! }
        .to change { job.reload.state }.from("landing").to("approved")

      expect(job.approved_at).to eq(approved_at)
      expect(job.landing_failure_reason).to include("No space left on device")
      expect(job.user.reload.landing_paused).to eq(true)
    end

    it "cleans unrepaired auto_merge workspaces on workflow.fail!" do
      job.update!(state: "landing")
      wf = Workflows::AutoMerge.instantiate(job: job)
      wf.update!(state: "running", started_at: 1.minute.ago)

      wf.fail!
      wf.save!

      expect(wf.reload.cleaned_up_at).to be_present
    end

    it "keeps auto_merge workspaces when a landing_fix step succeeded" do
      job.update!(state: "landing")
      wf = Workflows::AutoMerge.instantiate(job: job)
      wf.update!(state: "running", started_at: 1.minute.ago)
      Step.create!(workflow: wf, kind: "landing_fix", position: 99, state: "succeeded")

      wf.fail!
      wf.save!

      expect(wf.reload.cleaned_up_at).to be_nil
    end

    it "stops a job with runaway protection (not closed) when total workflows hit the limit" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
      (Job::MAX_TOTAL_WORKFLOWS - 1).times do
        described_class.create!(job: guarded_job, trigger_kind: "retry", state: "succeeded", finished_at: 1.minute.ago)
      end

      workflow = described_class.create!(job: guarded_job, trigger_kind: "retry")

      expect(guarded_job.reload).to be_failed
      expect(guarded_job.runaway_protection).to eq("too_many_workflows")
      expect(guarded_job).not_to be_closed
      expect(workflow.reload).to be_cancelled
      expect(Notification.where(job: guarded_job, kind: "job_failed")).to be_present
    end

    it "does not count workflows created before the latest job reopen toward the total runaway limit" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
      (Job::MAX_TOTAL_WORKFLOWS - 1).times do
        described_class.create!(
          job: guarded_job,
          trigger_kind: "retry",
          state: "succeeded",
          created_at: 2.days.ago,
          finished_at: 2.days.ago
        )
      end
      guarded_job.close_with_reason!("too_many_workflows")
      travel_to 1.day.ago do
        guarded_job.reopen!
        guarded_job.save!
      end

      workflow = nil
      expect {
        workflow = described_class.create!(job: guarded_job.reload, trigger_kind: "retry")
      }.to change { guarded_job.reload.workflows.count }.by(1)

      expect(guarded_job.reload).not_to be_closed
      expect(workflow.reload).to be_queued
      expect(Notification.where(job: guarded_job, kind: "job_failed")).to be_empty
    end

    it "applies runaway protection again on a reopened job when post-reopen workflows hit the limit" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")
      (Job::MAX_TOTAL_WORKFLOWS - 1).times do
        described_class.create!(
          job: guarded_job,
          trigger_kind: "retry",
          state: "succeeded",
          created_at: 2.days.ago,
          finished_at: 2.days.ago
        )
      end
      guarded_job.close_with_reason!("too_many_workflows")
      travel_to 1.day.ago do
        guarded_job.reopen!
        guarded_job.save!
      end
      (Job::MAX_TOTAL_WORKFLOWS - 1).times do
        described_class.create!(job: guarded_job.reload, trigger_kind: "retry", state: "succeeded")
      end

      workflow = described_class.create!(job: guarded_job.reload, trigger_kind: "retry")

      expect(guarded_job.reload).to be_failed
      expect(guarded_job.runaway_protection).to eq("too_many_workflows")
      expect(guarded_job).not_to be_closed
      expect(workflow.reload).to be_cancelled
      expect(Notification.where(job: guarded_job, kind: "job_failed")).to be_present
    end

    it "stops a job with runaway protection after too many consecutive failed workflows" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")

      Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS.times do
        workflow = described_class.create!(job: guarded_job, trigger_kind: "retry", state: "running", started_at: 1.minute.ago)
        workflow.fail!
        workflow.save!
      end

      expect(guarded_job.reload).to be_failed
      expect(guarded_job.runaway_protection).to eq("too_many_failed_workflows")
      expect(guarded_job).not_to be_closed
      expect(guarded_job.consecutive_failed_workflows_count).to eq(Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS)
    end

    it "does not count landing start blockers toward consecutive failed workflow protection" do
      guarded_job = Factories.job_record(
        user: job.user,
        repository: job.repository,
        state: "approved",
        approved_at: 1.minute.ago,
        approved_via: "operator",
        landing_failure_reason: "landing start blocked: workflow admission budget"
      )

      Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS.times do
        workflow = described_class.create!(
          job: guarded_job,
          trigger_kind: "merge_train",
          state: "running",
          started_at: 1.minute.ago,
          artifacts: {
            "failure_reason" => "landing start blocked: workflow admission budget",
            "start_blocked_reason" => "landing start blocked: workflow admission budget"
          }
        )
        workflow.fail!
        workflow.save!
      end

      expect(guarded_job.reload).to be_approved
      expect(guarded_job.runaway_protection).to be_nil
      expect(guarded_job.consecutive_failed_workflows_count).to eq(0)
    end

    it "does not re-trigger the guard when runaway_protection is already set" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "failed")
      guarded_job.update_columns(runaway_protection: "too_many_workflows")

      # Creating another workflow should not fire the guard again
      described_class.create!(job: guarded_job, trigger_kind: "retry", state: "queued")

      expect(Notification.where(job: guarded_job, kind: "job_failed")).to be_empty
    end

    it "does not count failed workflows across a successful workflow" do
      guarded_job = Factories.job_record(user: job.user, repository: job.repository, state: "implemented")

      (Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS - 1).times do
        workflow = described_class.create!(job: guarded_job, trigger_kind: "retry", state: "running", started_at: 1.minute.ago)
        workflow.fail!
        workflow.save!
      end
      described_class.create!(job: guarded_job, trigger_kind: "retry", state: "succeeded", finished_at: 30.seconds.ago)
      (Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS - 1).times do
        workflow = described_class.create!(job: guarded_job, trigger_kind: "retry", state: "running", started_at: 1.minute.ago)
        workflow.fail!
        workflow.save!
      end

      expect(guarded_job.reload).to be_open
      expect(guarded_job.consecutive_failed_workflows_count).to eq(Job::MAX_CONSECUTIVE_FAILED_WORKFLOWS - 1)
    end

    it "drives :running → :implemented on workflow.succeed! for follow-up workflows whose chain doesn't include pr_open" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: 1.minute.ago)

      expect { wf.succeed!; wf.save! }
        .to change { job.reload.state }.from("running").to("implemented")
    end

    it "marks the Job failed when a PR-producing workflow succeeds without publishing a PR" do
      job.update!(state: "running", pr_number: nil, external_pr_number: nil, fork_review_pr_number: nil)
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      wf.steps.create!(kind: "prepare", position: 0, state: "succeeded")
      wf.steps.create!(kind: "pr_open", position: 1, state: "cancelled")

      expect { wf.succeed!; wf.save! }
        .to change { job.reload.state }.from("running").to("failed")
    end

    it "does not fail a non-publication workflow merely because a pr_open step exists" do
      job.update!(state: "running", pr_number: nil, external_pr_number: nil, fork_review_pr_number: nil)
      wf = described_class.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: 1.minute.ago)
      wf.steps.create!(kind: "prepare", position: 0, state: "succeeded")
      wf.steps.create!(kind: "pr_open", position: 1, state: "cancelled")

      expect { wf.succeed!; wf.save! }
        .to change { job.reload.state }.from("running").to("implemented")
    end

    it "does not transition Job on workflow.succeed! when Job has already moved past :running (auto-approval path)" do
      # Steps::PrOpen + AutoApprovalRule already advanced the Job
      # to :approved before the workflow succeeds. workflow.succeed
      # must not regress it back.
      job.update!(state: "approved", approved_at: Time.current, approved_via: "operator")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)

      expect { wf.succeed!; wf.save! }
        .not_to change { job.reload.state }

      expect(job.reload.state).to eq("approved")
    end

    # Repro for Job 360's stuck state: workflow had a Run fail
    # mid-chain → cascaded → workflow → :failed → Job → :failed.
    # Operator clicked "Retry from failed step" → workflow.reopen
    # flipped :failed → :running but Job stayed :failed. The new
    # Run succeeded → workflow → :succeeded → propagate_succeed
    # found Job not :running and silently no-op'd. Job stayed
    # wedged at :failed forever.
    it "lifts a :failed Job through :queued → :implemented when workflow.succeed runs after a stuck reopen" do
      job.update!(state: "failed")
      wf = described_class.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: 1.minute.ago)

      expect { wf.succeed!; wf.save! }
        .to change { job.reload.state }.from("failed").to("implemented")
    end

    it "drives Job :failed → :running on workflow.reopen (Retry-from-failed-step)" do
      job.update!(state: "failed")
      wf = described_class.create!(job: job, trigger_kind: "pr_comment", state: "failed",
                                   started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      expect { wf.reopen!; wf.save! }
        .to change { job.reload.state }.from("failed").to("running")
    end

    it "drives Job :queued → :running on workflow.reopen" do
      job.update!(state: "queued")
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "failed",
                                   started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      expect { wf.reopen!; wf.save! }
        .to change { job.reload.state }.from("queued").to("running")
    end

    it "leaves Job state untouched on workflow.reopen when Job is already :running (no stuck propagation gap)" do
      job.update!(state: "running")
      wf = described_class.create!(job: job, trigger_kind: "pr_comment", state: "failed",
                                   started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      expect { wf.reopen!; wf.save! }
        .not_to change { job.reload.state }
    end

    it "leaves Job state untouched on workflow.reopen for auto_merge workflows" do
      job.update!(state: "landing")
      wf = described_class.create!(job: job, trigger_kind: "auto_merge", state: "failed",
                                   started_at: 2.minutes.ago, finished_at: 1.minute.ago)

      expect { wf.reopen!; wf.save! }
        .not_to change { job.reload.state }
    end
  end

  describe "#fail cancels orphan active Runs but preserves Steps" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }

    it "moves queued/running Runs to :cancelled and leaves queued Steps alone (for retry-from-failed-step)" do
      done_step    = Step.create!(workflow: wf, kind: "prepare",   position: 0, state: "succeeded", started_at: 1.minute.ago, finished_at: Time.current)
      failed_step  = Step.create!(workflow: wf, kind: "implement", position: 1, state: "failed",    started_at: 1.minute.ago, finished_at: Time.current)
      queued_step  = Step.create!(workflow: wf, kind: "summarize", position: 2)  # queued — orphan tail
      tail_step    = Step.create!(workflow: wf, kind: "pr_open",   position: 3)  # queued — orphan tail

      done_run    = Run.create!(job: job, step: done_step,   trigger_kind: "initial", state: "succeeded")
      failed_run  = Run.create!(job: job, step: failed_step, trigger_kind: "initial", state: "failed")
      orphan_run  = Run.create!(job: job, step: queued_step, trigger_kind: "initial")  # queued — speculatively created
      orphan_process = SpawnedProcess.create!(
        run: orphan_run,
        workflow: wf,
        kind: "grader",
        command: "bin/rspec-ci",
        hostname: "worker-1",
        started_at: 1.minute.ago
      )

      wf.start!
      wf.fail!
      wf.save!

      expect(wf).to be_failed

      # Orphan active Run gets cancelled so Job#any_active_run? clears
      # and the Retry button reappears in the UI.
      expect(orphan_run.reload.state).to eq("cancelled")
      expect(orphan_run.finished_at).to be_present
      expect(orphan_run.run_resource_summary).to have_attributes(
        host_pressure_level: "unknown",
        host_sample_confidence: "unknown"
      )
      expect(orphan_process.reload.kill_requested_at).to be_present

      # Queued tail Steps stay queued so Retry-from-failed-step can
      # reopen the failed Step and the dispatcher can advance through
      # the chain.
      expect(queued_step.reload.state).to eq("queued")
      expect(tail_step.reload.state).to   eq("queued")

      # Already-terminal records are untouched.
      expect(done_step.reload.state).to   eq("succeeded")
      expect(done_run.reload.state).to    eq("succeeded")
      expect(failed_step.reload.state).to eq("failed")
      expect(failed_run.reload.state).to  eq("failed")
    end

    it "puts a Step reopened for a rerun back to failed when it cancels the rerun before it started" do
      done_step = Step.create!(workflow: wf, kind: "implement", position: 0, state: "succeeded",
                               started_at: 2.minutes.ago, finished_at: 1.minute.ago)
      review = Step.create!(workflow: wf, kind: "visual_review", position: 1) # reopened: queued
      tail_step = Step.create!(workflow: wf, kind: "format", position: 2)
      Run.create!(job: job, step: done_step, trigger_kind: "initial", state: "succeeded")
      failed_run = Run.create!(job: job, step: review, trigger_kind: "initial", state: "failed",
                               started_at: 1.minute.ago, finished_at: Time.current)
      retry_run = Run.create!(job: job, step: review, trigger_kind: "initial")
      tail_run = Run.create!(job: job, step: tail_step, trigger_kind: "initial")

      wf.start!
      wf.fail!
      wf.save!

      expect(retry_run.reload).to be_cancelled
      expect(review.reload).to be_failed
      expect(failed_run.reload).to be_failed
      expect(RetryFailedStepEnqueuer.failed_step_for(wf.reload)).to eq(review)
      # A queued Step with no failure behind its cancelled Run is tail, kept
      # queued for retry-from-failed-step.
      expect(tail_run.reload).to be_cancelled
      expect(tail_step.reload).to be_queued
      expect(wf.reload).to be_failed
    end

    it "is idempotent — failing twice doesn't crash when there are no orphan Runs left" do
      Step.create!(workflow: wf, kind: "implement", position: 0, state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
      wf.start!
      wf.fail!
      wf.save!
      expect { wf.cancel_orphan_active_runs! }.not_to raise_error
    end

    it "does NOT cleanup the workspace (deliberate — retry-from-failed-step needs it)" do
      Step.create!(workflow: wf, kind: "implement", position: 0, state: "failed", started_at: 1.minute.ago, finished_at: Time.current)
      wf.start!
      wf.fail!
      wf.save!
      expect(wf.reload.cleaned_up_at).to be_nil
    end
  end

  describe "infrastructure workflow cleanup on fail" do
    let(:user) { Factories.user }
    let(:repo) { Factories.repository(user: user) }

    def make_infra_workflow
      infra_job = Factories.job_record(
        user: user,
        issue_number: nil,
        repository: repo,
        kind: "main_grader",
        issue_title: "main_grader:abc123"
      )
      described_class.create!(
        job: infra_job,
        trigger_kind: "main_grader",
        state: "running",
        started_at: 1.minute.ago
      )
    end

    it "cleans up the workspace immediately on fail — no retry window holds it" do
      wf = make_infra_workflow

      wf.fail!
      wf.save!

      expect(wf.reload.cleaned_up_at).to be_present
    end

    it "leaves the retry_available? false after fail (workspace was cleaned)" do
      wf = make_infra_workflow

      wf.fail!
      wf.save!

      expect(wf.reload.retry_available?).to eq(false)
    end

    it "does NOT clean up on fail for a retryable (non-infrastructure) workflow" do
      retryable_wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      Step.create!(workflow: retryable_wf, kind: "implement", position: 0, state: "failed", started_at: 1.minute.ago, finished_at: Time.current)

      retryable_wf.fail!
      retryable_wf.save!

      expect(retryable_wf.reload.cleaned_up_at).to be_nil
      expect(retryable_wf.retry_available?).to eq(true)
    end
  end

  describe "#retry_available? and #reopen: latest-workflow guard" do
    it "retry_available? is true for the only (latest) failed workflow" do
      wf = described_class.create!(job: job, trigger_kind: "initial")
      wf.update_columns(state: "failed", finished_at: Time.current)
      expect(wf.retry_available?).to eq(true)
    end

    it "retry_available? is false for a non-latest failed workflow" do
      old_wf = described_class.create!(job: job, trigger_kind: "initial")
      new_wf = described_class.create!(job: job, trigger_kind: "retry")
      old_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
      new_wf.update_columns(state: "failed", finished_at: 1.minute.ago)

      expect(old_wf.retry_available?).to eq(false)
      expect(new_wf.retry_available?).to eq(true)
    end

    it "uses a precomputed latest-workflow identity when supplied" do
      wf = described_class.create!(job: job, trigger_kind: "initial")
      wf.update_columns(state: "failed", finished_at: Time.current)
      reads = []
      capture = ->(event) { reads << event.payload[:sql] if event.payload[:sql].match?(/SELECT .*FROM .?workflows\b/i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        expect(wf.retry_available?(latest_for_job: true)).to eq(true)
        expect(wf.retry_available?(latest_for_job: false)).to eq(false)
      end
      expect(reads).to be_empty

      wf.update_columns(cleaned_up_at: Time.current)
      expect(wf.retry_available?(latest_for_job: true)).to eq(false)
    end

    it "latest_for_job? returns true when this is the only workflow" do
      wf = described_class.create!(job: job, trigger_kind: "initial")
      expect(wf.latest_for_job?).to eq(true)
    end

    it "latest_for_job? returns false when a newer workflow exists" do
      old_wf = described_class.create!(job: job, trigger_kind: "initial")
      _new_wf = described_class.create!(job: job, trigger_kind: "retry")
      old_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
      expect(old_wf.latest_for_job?).to eq(false)
    end

    it "reopen is blocked for a non-latest workflow (guard prevents the transition)" do
      old_wf = described_class.create!(job: job, trigger_kind: "initial")
      new_wf = described_class.create!(job: job, trigger_kind: "retry")
      old_wf.update_columns(state: "failed", finished_at: 5.minutes.ago)
      new_wf.update_columns(state: "failed", finished_at: 1.minute.ago)

      old_wf.reopen!
      expect(old_wf.reload).to be_failed
    end

    it "reopen succeeds for the latest workflow" do
      wf = described_class.create!(job: job, trigger_kind: "initial", state: "running", started_at: 1.minute.ago)
      wf.fail!
      wf.save!

      wf.reopen!
      wf.save!
      expect(wf.reload).to be_running
    end
  end

  describe "artifacts" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }

    it "round-trips JSON-serialized values" do
      wf.set_artifact!("pr_title", "Add greeting helper")
      wf.set_artifact!("pr_body", "Adds a tiny greet helper.")
      reloaded = described_class.find(wf.id)
      expect(reloaded.artifact("pr_title")).to eq("Add greeting helper")
      expect(reloaded.artifact("pr_body")).to eq("Adds a tiny greet helper.")
    end

    # A bag assignment on a long-lived instance used to write back every key it
    # had loaded, reverting keys another writer changed in the meantime.
    # formal/SyrusModel/Artifacts.lean proves the delta write cannot.
    it "does not revert a key another writer changed after the instance loaded" do
      wf.set_artifact!("review_head_sha", "old")
      stale = described_class.find(wf.id)
      loaded_bag = stale.artifacts
      expect(loaded_bag).to include("review_head_sha" => "old")
      described_class.find(wf.id).set_artifact!("review_head_sha", "new")

      stale.update!(artifacts: loaded_bag.merge("pr_title" => "Title"))

      reloaded = described_class.find(wf.id)
      expect(reloaded.artifact("review_head_sha")).to eq("new")
      expect(reloaded.artifact("pr_title")).to eq("Title")
    end

    it "persists a loaded value the caller mutated in place before reassigning" do
      wf.set_artifact!("notes", { "items" => [ "a" ] })
      instance = described_class.find(wf.id)
      bag = instance.artifacts
      bag["notes"]["items"] << "b"

      instance.update!(artifacts: bag)

      expect(described_class.find(wf.id).artifact("notes")).to eq("items" => %w[a b])
    end

    it "round-trips an unregistered key through every artifact API using external storage" do
      value = [ { "payload" => "x" * 20_000 } ]

      wf.update!(artifacts: { "previously_unknown_key" => value })

      reloaded = described_class.find(wf.id)
      expect(reloaded.artifact("previously_unknown_key")).to eq(value)
      expect(reloaded.artifacts).to eq("previously_unknown_key" => value)
      expect(reloaded.workflow_artifact_values.find_by!(key: "previously_unknown_key").value).to eq(value)
    end

    # `(workflow_id, key)` is uniquely indexed, and two Runs failing the same
    # Workflow within the same moment both assigned `failure_reason`, both saw
    # no row, and both inserted -- so the loser raised RecordNotUnique out of
    # an after_save callback. set_artifact! locks the workflows row first; this
    # path cannot inherit a lock, because an assignment that leaves the
    # workflows row unchanged performs no UPDATE to take one.
    #
    # The suite runs on one connection, so the winner commits first, through
    # another instance, after the loser loaded its artifacts without the key:
    # the state the losing save is in.
    it "overwrites a key another save inserted after this instance loaded its artifacts" do
      loser = described_class.find(wf.id)
      loaded = loser.artifacts
      described_class.find(wf.id).set_artifact!("failure_reason", "written by the winner")

      expect { loser.update!(artifacts: loaded.merge("failure_reason" => "written by the loser")) }.not_to raise_error

      expect(wf.workflow_artifact_values.reload.where(key: "failure_reason").count).to eq(1)
      expect(described_class.find(wf.id).artifact("failure_reason")).to eq("written by the loser")
    end

    it "updates only the external value row for any artifact" do
      wf.set_artifact!("head_sha", "abc123")
      wf.set_artifact!("iterations", [ [ { "output" => "first" } ] ])
      sql = []
      subscriber = lambda do |_name, _started, _finished, _id, payload|
        sql << payload[:sql] unless payload[:name] == "SCHEMA"
      end

      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        wf.set_artifact!("iterations", [ [ { "output" => "second" } ] ])
      end

      expect(sql.grep(/UPDATE [`\"]workflow_artifact_values[`\"]/i)).to be_present
      expect(sql.grep(/UPDATE [`\"]workflows[`\"]/i)).to be_empty
      expect(wf.reload.artifact("head_sha")).to eq("abc123")
    end

    # Starting one Job writes about a dozen artifact rows. Each new row's
    # required-workflow validation read this Workflow back by id, and each key
    # took a lookup, a uniqueness check and an insert of its own.
    it "writes new artifact rows in statements that do not grow with the number of keys" do
      write = lambda do |count|
        workflow = described_class.find(wf.id)
        added = (1..count).to_h { |index| [ "key_#{count}_#{index}", { "index" => index } ] }
        merged = workflow.artifacts.merge(added)
        sql = []
        subscriber = lambda do |_name, _started, _finished, _id, payload|
          sql << payload[:sql] unless payload[:name] == "SCHEMA" || payload[:cached]
        end
        ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
          workflow.update!(artifacts: merged)
        end
        expect(described_class.find(wf.id).artifacts).to include(added)
        sql
      end

      one = write.call(1)
      six = write.call(6)

      expect(six.size).to eq(one.size),
        "writing six new keys took #{six.size} statements and one took #{one.size}:\n#{six.join("\n")}"
      expect(six.grep(/FROM [`"]workflows[`"] WHERE [`"]workflows[`"]\.[`"]id[`"] = /i)).to be_empty,
        "read the workflow back while writing its artifacts:\n#{six.grep(/FROM [`"]workflows[`"]/i).join("\n")}"
    end

    it "rejects a blank artifact key instead of storing it" do
      expect { wf.update!(artifacts: { "" => "value" }) }.to raise_error(ArgumentError)
      expect(wf.workflow_artifact_values.reload).to be_empty
    end

    it "is nil-safe for unset keys" do
      expect(wf.artifact("never_set")).to be_nil
    end

    it "preserves prior keys when setting a new one (merge, not replace)" do
      wf.set_artifact!("a", 1)
      wf.set_artifact!("b", 2)
      expect(wf.reload.artifacts).to eq("a" => 1, "b" => 2)
    end

    it "does not overwrite another instance's newer artifact values" do
      wf.update!(artifacts: { "existing" => "old" })
      stale = described_class.find(wf.id)
      described_class.find(wf.id).set_artifact!("existing", "new")

      stale.set_artifact!("added", true)

      expect(wf.reload.artifacts).to eq("existing" => "new", "added" => true)
    end

    it "keeps a direct artifact write visible over a pending whole-bag snapshot" do
      wf.update!(artifacts: { "existing" => "old" })
      wf.artifacts = wf.artifacts.merge("pending" => true)

      wf.set_artifact!("existing", { nested_key: "new" })

      expect(wf.artifact("existing")).to eq("nested_key" => "new")
      wf.save!
      expect(wf.reload.artifacts).to eq("existing" => { "nested_key" => "new" }, "pending" => true)
    end

    it "does not delete an artifact added after a whole-bag assignment snapshot" do
      wf.update!(artifacts: { "existing" => "old", "remove" => true })
      stale = described_class.find(wf.id)
      stale.artifacts = { "existing" => "changed" }
      described_class.find(wf.id).set_artifact!("concurrent", true)

      stale.save!

      expect(wf.reload.artifacts).to eq("existing" => "changed", "concurrent" => true)
    end

    it "treats a nil artifact value as removing the external value" do
      wf.update!(artifacts: { "temporary" => "value", "kept" => true })

      expect { wf.set_artifact!("temporary", nil) }.not_to raise_error

      expect(wf.reload.artifacts).to eq("kept" => true)
      expect(wf.workflow_artifact_values.find_by(key: "temporary")).to be_nil
    end

    it "omits nil values during whole-bag replacement" do
      expect { wf.update!(artifacts: { "cleared" => nil, "kept" => true }) }.not_to raise_error

      expect(wf.reload.artifacts).to eq("kept" => true)
      expect(wf.workflow_artifact_values.find_by(key: "cleared")).to be_nil
    end

    it "deletes selected keys without overwriting another instance's artifacts" do
      wf.update!(artifacts: { "remove" => true, "existing" => "old" })
      stale = described_class.find(wf.id)
      described_class.find(wf.id).set_artifact!("existing", "new")
      described_class.find(wf.id).set_artifact!("added", true)

      stale.delete_artifacts!("remove")

      expect(wf.reload.artifacts).to eq("existing" => "new", "added" => true)
    end

    it "supports rich values (hashes, arrays — JSON serializes anything)" do
      wf.set_artifact!("test_plan", { steps: [ "rspec", "lint" ], note: "ok" })
      reloaded = described_class.find(wf.id)
      expect(reloaded.artifact("test_plan")).to eq("steps" => [ "rspec", "lint" ], "note" => "ok")
    end

    # Active Storage's attach only saves a record with no other pending
    # changes, so a dirty instance used to drop a later attachment.
    it "leaves the instance clean, so a later attach still saves" do
      wf.set_artifact!("a", { "summary" => {} })

      expect(wf).not_to be_changed
      wf.visual_artifacts.attach(io: StringIO.new("png"), filename: "a.png", content_type: "image/png")
      expect(described_class.find(wf.id).visual_artifacts).to be_attached
    end

    it "returns the merged hash for several artifacts and an empty hash for none" do
      expect(wf.artifacts).to eq({})
      wf.set_artifact!("a", 1)
      wf.update!(artifacts: wf.artifacts.merge("b" => { "c" => 2 }))

      expect(described_class.find(wf.id).artifacts).to eq("a" => 1, "b" => { "c" => 2 })
    end

    it "returns nil rather than raising for an unknown key" do
      expect(wf.artifact("nope")).to be_nil
      expect(described_class.find(wf.id).artifact("nope")).to be_nil
    end

    it "does not let a staged assignment mask a value written through another instance, and reload clears it" do
      wf.update!(artifacts: { "k" => "old" })
      stale = described_class.find(wf.id)
      stale.artifacts = { "k" => "staged" }
      described_class.find(wf.id).set_artifact!("k", "fresh")

      stale.reload
      expect(stale.artifact("k")).to eq("fresh")
      expect(stale.artifacts).to eq("k" => "fresh")
    end

    it "removes keys absent from a new assignment on save" do
      wf.update!(artifacts: { "keep" => 1, "drop" => 2 })
      wf.update!(artifacts: { "keep" => 1 })

      expect(described_class.find(wf.id).artifacts).to eq("keep" => 1)
    end

    it "reads the state-machine and admission artifacts" do
      wf.set_artifact!("cancelled_reason", "superseded_by_newer_workflow")
      wf.set_artifact!("start_blocked_reason", "no_capable_worker")
      wf.set_artifact!("cannot_proceed", { "reason" => "missing binary" })
      wf.set_artifact!("workflow_admission_override", { "by" => "op" })

      reloaded = described_class.find(wf.id)
      expect(reloaded.artifact("cancelled_reason")).to eq("superseded_by_newer_workflow")
      expect(reloaded.artifact("start_blocked_reason")).to eq("no_capable_worker")
      expect(reloaded.artifact("cannot_proceed")).to eq("reason" => "missing binary")
      expect(reloaded.artifacts["workflow_admission_override"]).to eq("by" => "op")
    end

    it "reads artifacts for a preloaded collection without a query per workflow" do
      3.times { |i| described_class.create!(job: job, trigger_kind: "initial").set_artifact!("merge_train_id", i) }
      rows = described_class.where(job_id: job.id).select(:id).preload(:workflow_artifact_values).to_a
      sql = []
      sub = ->(*, payload) { sql << payload[:sql] if payload[:sql] =~ /workflow_artifact_values/ }

      ActiveSupport::Notifications.subscribed(sub, "sql.active_record") do
        rows.each { |row| row.artifact("merge_train_id") }
      end

      expect(sql).to be_empty
    end

    it "no longer has a 16MB-capable inline column on workflows" do
      big = described_class.columns.select { |c| c.type == :text && c.limit.to_i >= 16_777_215 }
      expect(big.map(&:name)).to be_empty
      expect(described_class.column_names).not_to include("artifacts")
    end

    describe "#detected_plugins" do
      it "is empty before Steps::Prepare has recorded anything" do
        expect(wf.detected_plugins).to eq([])
      end

      it "reads back the plugin names Steps::Prepare recorded" do
        wf.set_artifact!("detected_plugins", [ "ruby", "syrus-rails", "javascript" ])
        expect(described_class.find(wf.id).detected_plugins).to eq([ "ruby", "syrus-rails", "javascript" ])
      end
    end
  end

  describe "#extend_chain!" do
    let(:wf) do
      described_class.create!(
        job: job,
        trigger_kind: "initial",
        chain_template: [
          { "type" => "retry_until", "max_iterations" => 3, "repair" => [ "implement" ], "check" => %w[grader_fanout grader_collect] }
        ]
      )
    end

    it "yields a mutable copy of chain_template and persists the mutation" do
      wf.extend_chain! do |template|
        template.find { |node| node["type"] == "retry_until" }["max_iterations"] = 9
      end

      expect(wf.reload.chain_template).to eq([
        { "type" => "retry_until", "max_iterations" => 9, "repair" => [ "implement" ], "check" => %w[grader_fanout grader_collect] }
      ])
    end

    it "does not mutate the original chain_template array in place before persisting" do
      original = wf.chain_template
      wf.extend_chain! { |template| template.first["max_iterations"] = 9 }

      expect(original.first["max_iterations"]).to eq(3)
    end
  end

  describe "#current_iteration" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }

    it "returns nil when the workflow has no loop steps" do
      Step.create!(workflow: wf, kind: "implement", position: 0)

      expect(wf.current_iteration).to be_nil
    end

    it "returns the highest iteration across active loop instances" do
      Step.create!(workflow: wf, kind: "implement", position: 0, loop_id: "loop-a", iteration: 2, state: "queued")
      Step.create!(workflow: wf, kind: "summarize", position: 1, loop_id: "loop-b", iteration: 3, state: "running")
      Step.create!(workflow: wf, kind: "pr_open", position: 2, loop_id: "loop-a", iteration: 1, state: "queued")

      expect(wf.current_iteration).to eq(3)
    end

    it "ignores completed loop steps" do
      Step.create!(workflow: wf, kind: "implement", position: 0, loop_id: "loop-a", iteration: 4, state: "succeeded")
      Step.create!(workflow: wf, kind: "summarize", position: 1, loop_id: "loop-a", iteration: 2, state: "running")

      expect(wf.current_iteration).to eq(2)
    end

    it "returns nil when all loop steps are completed" do
      Step.create!(workflow: wf, kind: "implement", position: 0, loop_id: "loop-a", iteration: 1, state: "succeeded")
      Step.create!(workflow: wf, kind: "summarize", position: 1, loop_id: "loop-a", iteration: 2, state: "failed")

      expect(wf.current_iteration).to be_nil
    end
  end

  describe "#record_run_failure!" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial").tap(&:start!).tap(&:save!) }

    it "increments failure_count" do
      expect { wf.record_run_failure! }.to change { wf.reload.failure_count }.by(1)
    end

    it "auto-fails the Workflow when count crosses AppSetting.max_job_failures" do
      cap = AppSetting.max_job_failures
      cap.times { wf.record_run_failure! }
      expect(wf.reload).to be_failed
    end

    # Regression: the limit failed the Workflow with an empty failure_reason,
    # so it read as failed for no reason at all.
    it "names the limit and the failure that reached it as the failure reason" do
      cap = AppSetting.max_job_failures
      wf.update!(failure_count: cap - 1)
      step = Step.create!(workflow: wf, kind: "format", position: 0, state: "failed")
      failed = Run.create!(job: job, step: step, trigger_kind: "initial", agent_provider: wf.agent_provider, state: "skipped")
      failed.update_columns(state: "failed")
      RunDiagnostic.create!(run: failed, error_class: "Steps::Base::StepFailed", error_message: "format check failed")

      wf.record_run_failure!

      wf.reload
      expect(wf).to be_failed
      expect(wf.failure_reason).to eq("run_failure_limit_reached (#{cap}/#{cap}): Steps::Base::StepFailed: format check failed")
      expect(wf.artifact("failure_reason")).to eq(wf.failure_reason)
      expect(wf.artifact("run_failure_limit")).to eq("failure_count" => cap, "max_job_failures" => cap)
    end

    it "rolls back the increment when the threshold transition hits a lock conflict" do
      cap = AppSetting.max_job_failures
      wf.update!(failure_count: cap - 1)
      transition_attempts = 0
      allow(wf).to receive(:fail!).and_wrap_original do |original|
        transition_attempts += 1
        raise ActiveRecord::LockWaitTimeout, "Lock wait timeout exceeded" if transition_attempts == 1

        original.call
      end

      expect { wf.record_run_failure! }.to raise_error(ActiveRecord::LockWaitTimeout)
      expect(wf.reload.failure_count).to eq(cap - 1)

      wf.record_run_failure!

      expect(wf.reload.failure_count).to eq(cap)
      expect(wf).to be_failed
    end

    it "does not affect other workflows on the same Job (per-Workflow scope)" do
      other_wf = described_class.create!(job: job, trigger_kind: "pr_comment")
      cap = AppSetting.max_job_failures
      cap.times { wf.record_run_failure! }
      expect(other_wf.reload.state).to eq("queued")
      expect(other_wf.failure_count).to eq(0)
    end
  end

  describe "#succeed (Rebase → AutoMerge handoff)" do
    let(:user) { Factories.user(github_token: "ghp_test") }
    let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

    def landing_job
      job = Factories.job_record(user: user, repository: repository, issue_number: 1,
                                  pr_number: 1, state: "implemented")
      job.approve!(via: "github_review")
      job
    end

    it "starts landing after a successful rebase of an approved Job" do
      job = landing_job
      job.update!(github_mergeable_state: "clean", mergeability_checked_at: Time.current)
      rebase_wf = Workflows::Rebase.instantiate(job: job)
      rebase_wf.update!(state: "running")

      rebase_wf.succeed!
      rebase_wf.save!

      expect(job.reload).to be_landing
      expect(job.workflows.where(trigger_kind: "auto_merge")).to be_present
    end

    # Regression, found by the simulator fuzzer: the hook launched the landing
    # inside the rebase's success transition, locking the new auto_merge
    # lineage while holding the rebase Workflow (NY40 row-lock order).
    it "re-dispatches the landing only once the rebase's success transaction commits" do
      job = landing_job
      rebase_wf = Workflows::Rebase.instantiate(job: job)
      rebase_wf.update!(state: "running")

      # A landing attempt with no mergeability data must refresh the PR.
      clear_enqueued_jobs
      described_class.transaction do
        rebase_wf.succeed!
        rebase_wf.save!
        expect(PollMergeStateJob).not_to have_been_enqueued.with(job.id)
      end

      expect(PollMergeStateJob).to have_been_enqueued.with(job.id)
    end

    # Regression, found by the paused-stack-rebase simulator scenario: the
    # stack rebase's hook had the same bug, launching the stack's Epic merge
    # train while holding the stack rebase Workflow.
    it "re-dispatches a stack rebase's approved members only once its success transaction commits" do
      job = landing_job
      stack_wf = described_class.create!(job: job, trigger_kind: "stack_rebase", state: "running")
      stack_wf.set_artifact!(StackRebasePlan::STACK_ARTIFACT, [ { "job_id" => job.id } ])

      # A landing attempt with no mergeability data must refresh the PR.
      clear_enqueued_jobs
      described_class.transaction do
        stack_wf.succeed!
        stack_wf.save!
        expect(PollMergeStateJob).not_to have_been_enqueued.with(job.id)
      end

      expect(PollMergeStateJob).to have_been_enqueued.with(job.id)
    end

    it "skips LandingQueueProcessor.try_land! when the succeeding workflow is not a rebase" do
      job = landing_job
      initial_wf = described_class.create!(job: job, trigger_kind: "initial", state: "running")

      allow(LandingQueueProcessor).to receive(:try_land!).and_call_original
      allow(LandingQueueProcessor).to receive(:try_land!).with(job, any_args)

      initial_wf.succeed!
      initial_wf.save!

      expect(LandingQueueProcessor).not_to have_received(:try_land!).with(job, any_args)
    end

    it "skips LandingQueueProcessor.try_land! when the Job is no longer approved" do
      job = Factories.job_record(user: user, repository: repository, issue_number: 1,
                                  pr_number: 1, state: "queued")
      rebase_wf = Workflows::Rebase.instantiate(job: job)
      rebase_wf.update!(state: "running")

      allow(LandingQueueProcessor).to receive(:try_land!).and_call_original
      allow(LandingQueueProcessor).to receive(:try_land!).with(job, any_args)

      rebase_wf.succeed!
      rebase_wf.save!

      expect(LandingQueueProcessor).not_to have_received(:try_land!).with(job, any_args)
    end

    it "swallows hook exceptions so the workflow state transition still commits" do
      job = landing_job
      rebase_wf = Workflows::Rebase.instantiate(job: job)
      rebase_wf.update!(state: "running")

      allow(LandingQueueProcessor).to receive(:try_land!).and_call_original
      allow(LandingQueueProcessor).to receive(:try_land!).with(job, any_args).and_raise(StandardError, "boom")

      expect {
        rebase_wf.succeed!
        rebase_wf.save!
      }.not_to raise_error

      expect(rebase_wf.reload).to be_succeeded
    end
  end

  describe "#succeed (AutoMerge → next landing handoff)" do
    let(:user) { Factories.user(github_token: "ghp_test") }
    let(:repository) { Factories.repository(user: user, auto_merge_enabled: true) }

    it "kicks the landing queue once when an auto_merge workflow succeeds" do
      job = Factories.job_record(user: user, repository: repository, issue_number: 1,
                                  pr_number: 1, state: "landing")
      auto_merge_wf = Workflows::AutoMerge.instantiate(job: job)
      auto_merge_wf.update!(state: "running")

      expect {
        auto_merge_wf.succeed!
        auto_merge_wf.save!
      }.to have_enqueued_job(LandingQueueProcessorJob).once
    end
  end

  describe "workflow success hooks" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial", state: "running") }

    it "applies the matching workflow template's hook to the succeeded workflow" do
      allow(Workflows::Initial).to receive(:after_success) do |workflow|
        workflow.set_artifact!("hook_result", "initial")
      end

      wf.succeed!

      expect(wf.reload.artifact("hook_result")).to eq("initial")
    end

    it "logs and swallows exceptions raised by the hook" do
      allow(Workflows::Initial).to receive(:after_success).and_raise(StandardError, "boom")
      allow(Rails.logger).to receive(:warn).and_call_original

      wf.succeed!
      expect(wf.reload).to be_succeeded
      expect(Rails.logger).to have_received(:warn).with(a_string_including("after_success", "StandardError", "boom")).at_least(:once)
    end

    # A hook runs inside the terminal transition's transaction. Swallowing its
    # error without a savepoint committed whatever it wrote before raising --
    # a MergeTrainFailureHandler that failed half-way could leave its train
    # active beside partial bookkeeping. The hook is all-or-nothing now; the
    # transition itself still commits.
    it "rolls back a failing hook's partial writes without rolling back the caller" do
      original_title = job.issue_title
      allow(Workflows::Initial).to receive(:after_success) do |workflow|
        workflow.job.update_column(:issue_title, "half-written")
        raise StandardError, "boom"
      end

      wf.succeed!

      expect(job.reload.issue_title).to eq(original_title)
      expect(wf.reload.state).to eq("succeeded")
    end

    it "lets a deadlock through, since the database already rolled the caller back" do
      allow(Workflows::Initial).to receive(:after_success).and_raise(ActiveRecord::Deadlocked, "deadlock")

      expect { wf.succeed! }.to raise_error(ActiveRecord::Deadlocked)
    end

    it "no-ops for an unknown trigger_kind without raising" do
      wf.update_column(:trigger_kind, "no_longer_registered")

      # Retired trigger kinds cannot pass current model validation.
      expect { Workflows::LifecyclePropagation.succeeded!(wf) }.not_to raise_error
      expect(wf.finished_at).to be_present
    end
  end

  describe "Workflows::PrFeedback.after_success" do
    let(:job) { Factories.job_with_run }
    let!(:comment) do
      PrReviewComment.create!(
        job: job,
        pr_type: "direct",
        comment_kind: "issue",
        github_comment_id: 1,
        github_handle: "reviewer",
        attributed_to: "external",
        actionable: true,
        body: "Please fix this",
        handling_state: "active",
        comment_created_at: Time.iso8601("2026-05-17T18:00:00Z")
      )
    end
    let(:wf) do
      described_class.create!(
        job: job,
        trigger_kind: "pr_comment",
        state: "running",
        artifacts: { "pr_comments" => [
          { "id" => 1, "created_at" => "2026-05-17T18:00:00Z" },
          { "id" => 2, "created_at" => "2026-05-17T20:30:00Z" }
        ],
        "pr_review_comment_ids" => [ comment.id ] }
      )
    end

    it "marks the job's feedback as addressed and marks source comments handled" do
      Workflows::PrFeedback.after_success(wf)

      expect(job.reload.last_feedback_addressed_at).to be_within(1.second).of(Time.iso8601("2026-05-17T20:30:00Z"))
      expect(comment.reload.handling_state).to eq("handled")
      expect(comment.handled_at).to be_present
      expect(comment.actioned_at).to be_present
    end

    it "is a no-op when artifacts has no pr_comments" do
      wf.update!(artifacts: {})

      expect { Workflows::PrFeedback.after_success(wf) }.not_to change { job.reload.last_feedback_addressed_at }
    end

    it "marks source comments failed with the failed run outcome" do
      step = Step.create!(workflow: wf, kind: "respond", details: {}, state: "failed")
      Run.create!(job: job, step: step, trigger_kind: "pr_comment", state: "failed", agent_outcome: "rate_limit")

      Workflows::PrFeedback.after_fail(wf)

      comment.reload
      expect(comment.handling_state).to eq("failed")
      expect(comment.handling_failure_reason).to eq("rate_limit")
      expect(comment.actioned_at).to be_nil
    end

    it "leaves source comments active when feedback is cancelled by an Epic-wide workflow lock" do
      wf.update!(artifacts: wf.artifacts.merge("cancelled_reason" => EpicWorkflowLock::BLOCK_REASON))

      Workflows::PrFeedback.after_cancel(wf)

      comment.reload
      expect(comment.handling_state).to eq("active")
      expect(comment.handling_failure_reason).to be_nil
      expect(comment.actioned_at).to be_nil
    end
  end

  describe "#set_typed_artifact!" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }

    it "appends a typed artifact entry" do
      entry = wf.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: { "tables" => 3 })

      expect(entry).to include("type" => "rails_schema_erd", "title" => "Schema ERD", "payload" => { "tables" => 3 })
      expect(entry["created_at"]).to be_present
      expect(wf.reload.artifact("typed_artifacts")).to contain_exactly(entry)
    end

    it "replaces an existing entry with the same type" do
      wf.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: { "tables" => 3 })
      wf.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: { "tables" => 5 })

      entries = wf.reload.artifact("typed_artifacts")
      expect(entries.size).to eq(1)
      expect(entries.first["payload"]).to eq({ "tables" => 5 })
    end

    it "accumulates entries with different types" do
      wf.set_typed_artifact!(type: "rails_schema_erd", title: "ERD", payload: {})
      wf.set_typed_artifact!(type: "rails_migration_diff", title: "Migration Diff", payload: {})

      expect(wf.reload.artifact("typed_artifacts").map { |e| e["type"] }).to contain_exactly("rails_schema_erd", "rails_migration_diff")
    end

    it "always stamps workflow_id and trigger_kind provenance" do
      entry = wf.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: {})

      expect(entry).to include("workflow_id" => wf.id, "trigger_kind" => "initial")
    end

    it "records optional run/step/diff-review provenance when supplied" do
      entry = wf.set_typed_artifact!(
        type: "rails_schema_erd", title: "Schema ERD", payload: {},
        run_id: 42, step_id: 99, base_sha: "aaa", head_sha: "bbb", diff_review_version_id: 7
      )

      expect(entry).to include(
        "run_id" => 42, "step_id" => 99, "base_sha" => "aaa", "head_sha" => "bbb", "diff_review_version_id" => 7
      )
    end

    it "omits optional provenance keys entirely when not supplied" do
      entry = wf.set_typed_artifact!(type: "rails_schema_erd", title: "Schema ERD", payload: {})

      expect(entry.keys).not_to include("run_id", "step_id", "base_sha", "head_sha", "diff_review_version_id")
    end
  end

  describe "visual artifact blob helpers" do
    let(:wf) { described_class.create!(job: job, trigger_kind: "initial") }
    let(:png_bytes) { "\x89PNG\r\n\x1a\n".b }

    describe "#attach_visual_artifact!" do
      it "attaches an image blob tagged with the artifact type" do
        wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")

        attachment = wf.visual_artifact_for("visual_review_screenshot")
        expect(attachment).to be_present
        expect(attachment.filename.to_s).to eq("screenshot.png")
        expect(attachment.content_type).to eq("image/png")
        expect(attachment.download).to eq(png_bytes)
      end

      it "purges the previous blob when re-attaching the same type" do
        wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "first.png")
        first_blob_id = wf.visual_artifact_for("visual_review_screenshot").blob.id

        wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "second.png")

        expect(wf.visual_artifacts.count).to eq(1)
        expect(wf.visual_artifact_for("visual_review_screenshot").filename.to_s).to eq("second.png")
        expect(ActiveStorage::Blob.exists?(first_blob_id)).to be(false)
      end

      # Regression: attach(io:) committed the attachment and uploaded after
      # commit, so a storage outage left attachments whose files were missing.
      it "records nothing and keeps the previous artifact when the upload fails" do
        wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "first.png")
        allow(ActiveStorage::Blob.service).to receive(:upload).and_raise(Errno::ETIMEDOUT, "minio:9000")

        expect {
          wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "second.png")
        }.to raise_error(Errno::ETIMEDOUT)

        expect(ActiveStorage::Blob.where(filename: "second.png")).to be_empty
        expect(wf.reload.visual_artifact_for("visual_review_screenshot").filename.to_s).to eq("first.png")
      end

      it "keeps blobs for different types independent" do
        wf.attach_visual_artifact!(type: "home_screenshot", data: png_bytes, content_type: "image/png", filename: "home.png")
        wf.attach_visual_artifact!(type: "login_screenshot", data: png_bytes, content_type: "image/png", filename: "login.png")

        expect(wf.visual_artifacts.count).to eq(2)
        expect(wf.visual_artifact_for("home_screenshot").filename.to_s).to eq("home.png")
        expect(wf.visual_artifact_for("login_screenshot").filename.to_s).to eq("login.png")
      end
    end

    describe "#visual_artifact_for" do
      it "returns nil when no blob is attached for the type" do
        expect(wf.visual_artifact_for("visual_review_screenshot")).to be_nil
      end
    end

    describe "#purge_visual_artifact!" do
      it "removes the attachment for the given type" do
        wf.attach_visual_artifact!(type: "visual_review_screenshot", data: png_bytes, content_type: "image/png", filename: "screenshot.png")

        wf.purge_visual_artifact!("visual_review_screenshot")

        expect(wf.reload.visual_artifact_for("visual_review_screenshot")).to be_nil
      end

      it "is a no-op when no blob is attached" do
        expect { wf.purge_visual_artifact!("visual_review_screenshot") }.not_to raise_error
      end
    end
  end

  describe "#schedule_auto_retry!" do
    let(:workflow) { job.latest_workflow }

    it "enqueues WorkEngine::ReconcileJob when the workflow is failed" do
      workflow.update_columns(state: "failed", finished_at: Time.current)

      expect {
        workflow.schedule_auto_retry!
      }.to have_enqueued_job(WorkEngine::ReconcileJob).with(
        source: "Workflow",
        job_id: job.id,
        workflow_id: workflow.id,
        run_id: nil
      )
    end

    it "is a no-op when the workflow is not failed" do
      expect {
        workflow.schedule_auto_retry!
      }.not_to have_enqueued_job(WorkEngine::ReconcileJob)
    end

    it "swallows a transient SolidQueue enqueue failure instead of raising" do
      workflow.update_columns(state: "failed", finished_at: Time.current)
      allow(WorkEngine::Reconciler).to receive(:request).and_raise(
        SolidQueue::Job::EnqueueError, "Can't connect to server on 'syrus-mysql' (115)"
      )

      expect { workflow.schedule_auto_retry! }.not_to raise_error
    end

    it "does not crash the caller when the after_update_commit callback fires during a failure cascade" do
      allow(WorkEngine::Reconciler).to receive(:request).and_raise(
        SolidQueue::Job::EnqueueError, "Can't connect to server on 'syrus-mysql' (115)"
      )

      expect { workflow.update!(state: "failed", finished_at: Time.current) }.not_to raise_error
    end
  end
  describe "#latest_run" do
    let(:user) { Factories.user }
    let(:repository) { Factories.repository(user: user) }
    let(:job) { Factories.job_record(user: user, repository: repository) }
    let(:workflow) { Workflow.create!(job: job, user: user, trigger_kind: "initial", state: "running") }

    def run_on(step, created_at:, state: "succeeded")
      Run.create!(job: job, user: user, step: step, trigger_kind: "initial", state: state,
        created_at: created_at, agent_diff: "diff --git a/a.rb b/a.rb\n" + ("+x\n" * 64))
    end

    it "returns the newest Run across every Step of the Workflow" do
      first_step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      second_step = Step.create!(workflow: workflow, kind: "grader", position: 2, state: "succeeded")
      run_on(first_step, created_at: 10.minutes.ago)
      newest = run_on(second_step, created_at: 1.minute.ago)
      run_on(first_step, created_at: 5.minutes.ago)

      expect(workflow.latest_run).to eq(newest)
    end

    it "breaks a created_at tie by id, matching the previous ordering" do
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      at = 3.minutes.ago
      run_on(step, created_at: at)
      newest = run_on(step, created_at: at)

      expect(workflow.latest_run).to eq(newest)
    end

    it "returns nil when the Workflow has no Runs" do
      Step.create!(workflow: workflow, kind: "implement", position: 1, state: "queued")

      expect(workflow.latest_run).to be_nil
    end

    it "returns nil when the Workflow has no Steps" do
      expect(workflow.latest_run).to be_nil
    end

    it "does not sort whole Run rows to find the newest" do
      step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      3.times { |index| run_on(step, created_at: (index + 1).minutes.ago) }

      offenders = wide_row_sort_statements { workflow.latest_run }

      expect(offenders).to be_empty
    end

    it "agrees with the whole-row ordering it replaced" do
      first_step = Step.create!(workflow: workflow, kind: "implement", position: 1, state: "succeeded")
      second_step = Step.create!(workflow: workflow, kind: "grader", position: 2, state: "succeeded")
      run_on(first_step, created_at: 8.minutes.ago)
      run_on(second_step, created_at: 2.minutes.ago)
      run_on(second_step, created_at: 4.minutes.ago)

      expect(workflow.latest_run).to eq(workflow.runs.order(:created_at).last)
    end
  end
end
