require "rails_helper"

RSpec.describe RecoveryDecision do
  def failed_workflow(cleaned_up_at: nil)
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "initial", state: "failed", cleaned_up_at:)
    [ job, workflow ]
  end

  def add_failed_step(workflow, classification: nil)
    step = workflow.steps.create!(kind: "implement", position: 1, state: "failed")
    run = step.runs.create!(job: workflow.job, trigger_kind: workflow.trigger_kind, state: "failed")
    run.create_run_failure_classification!(
      classification:, retryable: true, confidence: 0.9, classified_at: Time.current
    ) if classification
    step
  end

  it "presents an undeclared failure as an operator decision" do
    job, workflow = failed_workflow
    add_failed_step(workflow)

    english = described_class.for(job:, workflow:)
    expect(english).to have_attributes(
      kind: "undeclared", recommended_action: "operator_only", outcome: "operator_needed"
    )
  end

  it "recommends guided repair and retains measured no-progress evidence" do
    job, workflow = failed_workflow
    add_failed_step(workflow, classification: "grader_failure").update!(
      kind: "grader_collect", loop_id: "grade-loop", iteration: 3
    )
    workflow.set_artifact!(GraderLoopProgress::STOP_ARTIFACT_KEY, {
      "reason" => GraderLoopProgress::NO_PROGRESS_REASON,
      "previous_iteration" => 2,
      "current_iteration" => 3,
      "explanation" => "failing set unchanged",
      "failing_set" => [ "frontend\0renders the recovery action" ],
      "rounds" => [
        { "iteration" => 2, "failing_set" => [ "frontend\0renders the recovery action" ] },
        { "iteration" => 3, "failing_set" => [ "frontend\0renders the recovery action" ],
          "grader_results" => [ { "name" => "frontend" }, { "name" => "unrelated timeout" } ] }
      ]
    })

    decision = described_class.for(job:, workflow:)

    expect(decision).to have_attributes(kind: "no_progress", recommended_action: "repair_with_guidance", mode: "failed_step")
    expect(decision.evidence[:measured_failure_identities]).to eq([ "frontend\0renders the recovery action" ])
    expect(decision.evidence[:compared_iterations]).to include("previous_iteration" => 2, "current_iteration" => 3)
  end

  it "recommends a fresh implementation when the workspace is unavailable" do
    job, workflow = failed_workflow(cleaned_up_at: Time.current)

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "cleaned_up", recommended_action: "fresh_implementation", mode: "implementation"
    )
  end

  it "presents a declared fresh implementation allowed by the work-definition policy" do
    job, workflow = failed_workflow
    add_failed_step(workflow, classification: "git_state_corrupt")

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "git_state_corrupt", recommended_action: "fresh_implementation", mode: "implementation"
    )
  end

  it "does not infer recovery from an undeclared workflow artifact" do
    job, workflow = failed_workflow
    workflow.set_artifact!(GraderLoopProgress::ARTIFACT_KEY, [
      { "iteration" => 1, "transient_only" => true, "failing_set" => [] }
    ])

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "undeclared", recommended_action: "operator_only"
    )
  end

  it "does not special-case the dead agent_interrupted classification" do
    job, workflow = failed_workflow
    add_failed_step(workflow, classification: "agent_interrupted")

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "undeclared", recommended_action: "operator_only", mode: "operator_only"
    )
  end

  it "presents the publication handler's declared fresh-session retry" do
    job, workflow = failed_workflow
    step = add_failed_step(workflow, classification: "pr_open_validated_head_lost")
    step.update!(kind: "pr_open")

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "pr_open_validated_head_lost",
      recommended_action: "retry_fresh_session",
      mode: "failed_step"
    )
  end

  it "does not invent guided repair for an undeclared measured failure" do
    job, workflow = failed_workflow
    add_failed_step(workflow, classification: "test_failure")

    expect(described_class.for(job:, workflow:)).to have_attributes(
      kind: "undeclared", recommended_action: "operator_only", mode: "operator_only"
    )
  end

  it "never restarts from base when no recovery target exists" do
    job = Factories.job_record(state: "failed")

    expect(described_class.for(job:)).to have_attributes(
      kind: "undeclared", recommended_action: "operator_only", mode: "operator_only"
    )
  end

  it "offers a retry from the failed Step behind a retry Run its Workflow's failure cancelled before it started" do
    job, workflow = failed_workflow
    workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
    review = workflow.steps.create!(kind: "visual_review", position: 2, state: "queued")
    workflow.steps.create!(kind: "format", position: 3, state: "queued")
    failed_run = review.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "failed", started_at: 10.minutes.ago)
    failed_run.create_run_failure_classification!(
      classification: "missing_required_tool_call", retryable: true, confidence: 1.0, classified_at: Time.current
    )
    review.runs.create!(job:, trigger_kind: workflow.trigger_kind, state: "cancelled", finished_at: Time.current)

    decision = described_class.for(job:, workflow:)

    expect(decision).to have_attributes(kind: "stranded_step", mode: "failed_step", recommended_action: "resume")
    expect(decision.evidence).to include(
      source_step_id: review.id, source_run_id: failed_run.id, failure_classification: "missing_required_tool_call"
    )
  end
end
