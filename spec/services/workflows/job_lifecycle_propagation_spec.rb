require "rails_helper"

RSpec.describe Workflows::JobLifecyclePropagation do
  Workflow::TriggerKind::IMPLEMENTED_STATE_COMPATIBLE_VALUES.each do |kind|
    it "keeps an implemented Job approvable when a #{kind} workflow starts" do
      job = Factories.job_record(state: "implemented")
      workflow = Workflow.create!(job: job, trigger_kind: kind, state: "running")

      described_class.start!(workflow)

      expect(job.reload).to be_implemented
    end
  end

  it "closes a failed workflow as not_needed when the failed run produced no changes" do
    job = Factories.job
    workflow = job.workflows.last
    run = job.initial_run

    job.update_columns(state: "running")
    workflow.update_columns(state: "failed")
    run.update_columns(state: "failed")
    run.create_run_diagnostic!(
      error_class: "Steps::Base::NoChangesProduced",
      error_message: "agent produced no changes"
    )

    described_class.fail!(workflow.reload)

    expect(job.reload).to be_closed
    expect(job.closure_reason).to eq("not_needed")
  end

  it "fails the Job when a retried run fails for a reason other than no changes" do
    job = Factories.job
    workflow = job.workflows.last
    step = workflow.steps.first
    no_changes_run = job.initial_run

    job.update_columns(state: "running")
    workflow.update_columns(state: "failed")
    step.update_columns(state: "failed")
    no_changes_run.update_columns(state: "failed", created_at: 2.minutes.ago)
    no_changes_run.create_run_diagnostic!(
      error_class: "Steps::Base::NoChangesProduced",
      error_message: "agent produced no changes"
    )
    step.runs.create!(
      job: job,
      trigger_kind: workflow.trigger_kind,
      state: "failed",
      created_at: 1.minute.ago
    ).create_run_diagnostic!(
      error_class: "Steps::Base::StepFailed",
      error_message: "worker died"
    )

    described_class.fail!(workflow.reload)

    expect(job.reload).to be_failed
    expect(job.closure_reason).to be_nil
  end

  # fail! already ignored a Workflow that is no longer the Job's current
  # attempt; cancel! did not, so cancelling an older Workflow failed a Job a
  # newer Workflow was actively working on. For job-scoped work the WorkUnit
  # lock keeps two active Workflows apart; Epic-scoped Workflows (Epic-wide
  # feedback, with this Job as their representative) do not hold it.
  it "does not fail the Job when an older Workflow is cancelled while a newer one works on it" do
    job = Factories.job
    older = job.workflows.last
    older.work_unit&.preempt!(reason: "operator_cancelled")
    newer = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "running", started_at: Time.current)
    unit = WorkUnit.new(work_intent: older.work_unit.work_intent, kind: "pr_comment", state: "running",
                        repository: job.repository, scope_type: "epic", scope_id: 1, workflow: newer)
    unit.save!(validate: false)
    unit.work_unit_members.create!(job: job, role: "primary")
    job.update_columns(state: "running")
    older.update_columns(state: "cancelled", finished_at: Time.current)
    older.set_artifact!("cancelled_reason", "operator_cancelled")

    described_class.cancel!(older.reload)

    expect(job.reload).to be_running
  end

  # fail! defers to a newer active Workflow, which decides the Job's state when
  # it ends. A child that manages its own Job lifecycle (a visual_diff, which
  # holds no Job lock) never decides it: none of its ends propagate. Deferring
  # to one dropped the failure, and the Job read running with nothing working
  # on it until the drift repair.
  it "fails the Job when its Workflow fails while a lifecycle-owning child is still active" do
    job = Factories.job
    parent = job.workflows.last
    parent.work_unit&.preempt!(reason: "operator_cancelled")
    child = Workflow.create!(job: job, trigger_kind: "visual_diff", state: "running", started_at: Time.current)
    unit = WorkUnit.new(work_intent: parent.work_unit.work_intent, kind: "visual_diff", state: "running",
                        repository: job.repository, scope_type: "job", scope_id: job.id, workflow: child)
    unit.save!(validate: false)
    unit.work_unit_members.create!(job: job, role: "primary")
    expect(child).to be_infrastructure_workflow
    job.update_columns(state: "running")
    parent.update_columns(state: "failed", finished_at: Time.current)

    described_class.fail!(parent.reload)

    expect(job.reload).to be_failed
  end

  it "still fails the Job when its only Workflow is cancelled" do
    job = Factories.job
    workflow = job.workflows.last
    job.update_columns(state: "running")
    workflow.work_unit&.preempt!(reason: "operator_cancelled")
    workflow.update_columns(state: "cancelled", finished_at: Time.current)
    workflow.set_artifact!("cancelled_reason", "operator_cancelled")

    described_class.cancel!(workflow.reload)

    expect(job.reload).to be_failed
  end

  it "does not overwrite a Job state owned by later lifecycle phases" do
    job = Factories.job
    workflow = job.workflows.last
    run = job.initial_run

    job.update_columns(state: "implemented")
    workflow.update_columns(state: "failed")
    run.update_columns(state: "failed")
    run.create_run_diagnostic!(
      error_class: "Steps::Base::NoChangesProduced",
      error_message: "agent produced no changes"
    )

    expect { described_class.fail!(workflow.reload) }
      .not_to change { job.reload.attributes.slice("state", "closure_reason") }
  end
end

RSpec.describe Workflows::JobLifecyclePropagation, "ci_failure no-diff follow-up" do
  def failing_ci_workflow(job, head_sha: "abc123")
    workflow = job.workflows.create!(trigger_kind: "ci_failure", state: "failed")
    workflow.set_artifact!("head_sha", head_sha)
    workflow.set_artifact!("failed_checks", [ { "name" => "rspec" } ])
    run = job.initial_run
    run.update_columns(state: "failed")
    allow(workflow).to receive_message_chain(:runs, :where, :reorder, :first).and_return(run)
    run.create_run_diagnostic!(error_class: "Steps::Base::NoChangesProduced", error_message: "none")
    workflow
  end

  it "preserves the PR and returns the Job to implemented instead of closing" do
    job = Factories.job
    job.update_columns(state: "running", pr_number: 42)
    workflow = failing_ci_workflow(job)
    allow(PollPullRequestJob).to receive(:perform_later)

    described_class.fail!(workflow)

    expect(job.reload).to be_implemented
    expect(job.closure_reason).to be_nil
    outcome = workflow.artifact("ci_failure_outcome")
    expect(outcome).to include("outcome" => "inconclusive", "head_sha" => "abc123", "check_names" => [ "rspec" ])
    expect(PollPullRequestJob).to have_received(:perform_later).with(job.id)
  end

  it "keeps an approved Job approved and records passing reproduction evidence" do
    job = Factories.job
    job.update_columns(state: "approved", pr_number: 42, last_ci_handled_sha: "abc123", pr_checks_checked_at: Time.current)
    workflow = failing_ci_workflow(job)
    workflow.steps.create!(
      kind: "grader", state: "succeeded", position: 99,
      details: { "command" => "bin/rspec spec/a_spec.rb", "source_sha" => "abc123", "exit_code" => 0 }
    )
    allow(PollPullRequestJob).to receive(:perform_later)

    described_class.fail!(workflow)

    expect(job.reload).to be_approved
    expect(job.pr_checks_checked_at).to be_nil
    expect(workflow.artifact("ci_failure_outcome")).to include(
      "outcome" => "failure_not_reproduced",
      "reproduction_command" => "bin/rspec spec/a_spec.rb",
      "reproduction_sha" => "abc123"
    )
  end

  it "escalates after repeated non-reproductions on the same SHA without closing" do
    job = Factories.job
    job.update_columns(state: "running", pr_number: 42)
    prior = job.workflows.create!(trigger_kind: "ci_failure", state: "failed")
    prior.set_artifact!("head_sha", "abc123")
    prior.set_artifact!("ci_failure_outcome", { "head_sha" => "abc123" })
    workflow = failing_ci_workflow(job)

    described_class.fail!(workflow)

    expect(job.reload).to be_implemented
    expect(job.landing_failure_reason).to include("ci_failure_not_reproduced")
    expect(workflow.artifact("ci_failure_outcome")["escalated"]).to be(true)
  end

  # Regression: a CI repair loop's agent that gives up without a diff, after a
  # grader in the same Workflow already reproduced the failure, fell past the
  # not-reproduced branch into the generic "no changes" rule, which closes the
  # Job as `not_needed`. The Job had an open, unmerged PR; closing it threw
  # that work away, and the `landed` dependency mode treats a `not_needed`
  # closure as landed, so dependents went ahead as if it had merged. A repair
  # follow-up on a Job with a PR is never evidence that the Job's work is empty.
  it "fails, rather than closes, a Job with a PR when a repair gives up after a reproduced failure" do
    job = Factories.job
    job.update_columns(state: "running", pr_number: 42)
    workflow = failing_ci_workflow(job)
    workflow.steps.create!(
      kind: "grader", state: "failed", position: 99,
      details: { "command" => "bin/rspec spec/a_spec.rb", "exit_code" => 1, "output" => "1 example, 1 failure" }
    )

    described_class.fail!(workflow)

    expect(job.reload.attributes.slice("state", "closure_reason")).to eq("state" => "failed", "closure_reason" => nil)
  end
end
