require "rails_helper"

RSpec.describe Recovery::Plan do
  def failed_workflow(trigger_kind: "initial", reason: nil)
    job = Factories.job_record(state: "failed")
    Workflow.create!(job:, trigger_kind:, state: "failed", failure_reason: reason)
  end

  def failed_step(workflow, kind:, classification: nil, failure_code: nil, position: 1, loop_id: nil, iteration: 0)
    step = workflow.steps.create!(
      kind:, position:, state: "failed", loop_id:, iteration:,
      details: failure_code ? { "failure_code" => failure_code } : {}
    )
    run = step.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind, state: "failed")
    if classification
      run.create_run_failure_classification!(
        classification:, retryable: true, confidence: 1.0, classified_at: Time.current
      )
    end
    step
  end

  it "resolves a workflow shape before an unrelated failed-step declaration" do
    workflow = failed_workflow(reason: "no_runnable_steps_after_cancellation")
    failed_step(workflow, kind: "implement", classification: "timeout")
    workflow.steps.create!(kind: "summarize", position: 2, state: "cancelled")

    expect(described_class.for(workflow)).to have_attributes(
      kind: "cancelled_tail", recommended_action: "rerun_unchanged", shape: be_present
    )
  end

  it "resolves a blocked question to the blocked step and run" do
    job = Factories.job_record(state: "running")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "blocked",
      artifacts: { "cannot_proceed" => { "reason" => "Need a choice" } })
    step = workflow.steps.create!(kind: "implement", position: 1, state: "blocked")
    run = step.runs.create!(job:, trigger_kind: "initial", state: "blocked")

    expect(described_class.for(workflow)).to have_attributes(
      recommended_action: "answer_question", step:, run:
    )
  end

  it "uses the run classification before the step failure code" do
    workflow = failed_workflow
    failed_step(workflow, kind: "implement", classification: "timeout", failure_code: "agent_gave_up_waiting")

    expect(described_class.for(workflow)).to have_attributes(
      problem_code: "timeout", recommended_action: "retry_fresh_session"
    )
  end

  it "falls through to the step failure code when the run classification is undeclared" do
    workflow = failed_workflow
    failed_step(workflow, kind: "implement", classification: "agent_interrupted", failure_code: "agent_gave_up_waiting")

    expect(described_class.for(workflow)).to have_attributes(
      problem_code: "agent_interrupted", recommended_action: "resume"
    )
  end

  it "resolves a grade-loop declaration to its family target" do
    workflow = failed_workflow
    fanout = workflow.steps.create!(kind: "grader_fanout", position: 1, state: "succeeded", loop_id: "grade", iteration: 2)
    failed_step(workflow, kind: "grader_collect", classification: "grader_failure", position: 2, loop_id: "grade", iteration: 2)

    expect(described_class.for(workflow)).to have_attributes(
      recommended_action: "repair_with_guidance", step: fanout
    )
  end

  it "gates a declared continuation through an operator-only work definition" do
    workflow = failed_workflow(trigger_kind: "replay")
    failed_step(workflow, kind: "implement", classification: "timeout")

    expect(described_class.for(workflow)).to have_attributes(
      recommended_action: "operator_only", declared: false, automatic?: false,
      explanation: include("work definition requires an operator")
    )
  end

  # NY51 (decided B): rerunning the same idempotent Step after its worker died
  # is not a recovery decision the operator owns. Run failure propagation
  # already schedules it under every retry policy; the plan now says so too,
  # so the page no longer reads "Operator decision needed" while it runs.
  it "permits an in-place infrastructure rerun of an idempotent Step under an operator-only work definition" do
    workflow = failed_workflow(trigger_kind: "replay")
    grader = failed_step(workflow, kind: "grader", classification: "worker_died")

    expect(described_class.for(workflow, step: grader, run: grader.runs.last)).to have_attributes(
      declared: true, automatic?: true
    )
  end

  it "requires operator review for retryable failures of every operator-reviewed step kind" do
    operator_review_kinds = Step::Kind.entries.select { |entry| entry.repair_semantics == :operator_review }.map(&:kind)

    expect(operator_review_kinds).to include("deploy")

    operator_review_kinds.product(%w[worker_died timeout]).each do |kind, classification|
      workflow = failed_workflow
      step = failed_step(workflow, kind:, classification:)

      plan = described_class.for(workflow, step:, run: step.runs.last)

      expect(plan).to have_attributes(
        recommended_action: "operator_only", declared: false, automatic?: false
      ), "expected #{kind} #{classification} recovery to require operator review"
      expect(WorkEngine::RepairPlanner::Policies::RetryableRunFailure.action_for_plan(
        plan:, delayed_provider_retry: false, retry_budget_available: true,
        retry_whole_workflow_safe: true, branch_rewritten: false,
        session_available: true, workspace_available: true
      )).to eq(:operator_review_retryable_failure)
    end
  end

  it "never dispatches an automatic retry for any problem on an operator-reviewed step kind" do
    operator_review_kinds = Step::Kind.entries.select { |entry| entry.repair_semantics == :operator_review }.map(&:kind)

    operator_review_kinds.product(Problem::Kind.values).each do |kind, problem_code|
      workflow = failed_workflow
      step = failed_step(workflow, kind:, classification: problem_code)
      plan = described_class.for(workflow, step:, run: step.runs.last)

      expect(AutoRetryJob.dispatch_action(
        plan:, retry_kind: "failed_step", fresh_workflow_required: true
      )).to be_nil, "expected #{kind} #{problem_code} to prohibit automatic dispatch"
    end
  end

  it "gates a workflow shape through an operator-only work definition" do
    job = Factories.job_record(state: "failed")
    Workflow.create!(job:, trigger_kind: "initial", state: "succeeded")
    workflow = Workflow.create!(job:, trigger_kind: "replay", state: "failed", cleaned_up_at: Time.current)

    expect(described_class.for(workflow)).to have_attributes(
      kind: "cleaned_up", recommended_action: "operator_only", declared: false,
      explanation: include("work definition requires an operator")
    )
  end

  it "records undeclared recovery and never invents a restart" do
    workflow = failed_workflow
    failed_step(workflow, kind: "implement", classification: "agent_interrupted")
    counter = Syrus::Metrics.counter(:syrus_recovery_undeclared_total)

    expect { @plan = described_class.for(workflow) }.to change { counter.samples.to_h.values.sum }.by(1)
    expect(@plan).to have_attributes(recommended_action: "operator_only", declared: false)
  end
end
