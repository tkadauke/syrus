require "rails_helper"

RSpec.describe WorkEngine::RepairPlanner::Policies::RetryableRunFailure do
  def recovery_plan(recommended_action, automatic: true)
    instance_double(
      Recovery::Plan::Result,
      recommended_action:,
      automatic?: automatic
    )
  end

  def action_for(plan, **overrides)
    described_class.action_for_plan(
      plan:,
      delayed_provider_retry: false,
      retry_budget_available: true,
      retry_whole_workflow_safe: true,
      branch_rewritten: false,
      session_available: true,
      workspace_available: true,
      **overrides
    )
  end

  it "gates retryable merge-train rebuild-semantics failures before applying the run retry budget" do
    job = Factories.job_record(state: "failed")
    workflow = Workflow.create!(job:, trigger_kind: "merge_train", state: "failed")
    step = workflow.steps.create!(kind: "merge_train_build", position: 0, state: "failed")
    run = step.runs.create!(job:, trigger_kind: "merge_train", state: "failed")
    run.create_run_failure_classification!(
      classification: "provider_transient", retryable: true, confidence: 1.0,
      reason: "provider failed transiently", classified_at: Time.current
    )
    plan = Recovery::Plan.for(workflow, step:, run:)

    expect(plan).to have_attributes(recommended_action: "operator_only", declared?: false, automatic?: false)
    expect(action_for(plan, retry_budget_available: false)).to eq(:operator_review_retryable_failure)
  end

  it "still applies the retry budget to failed-step retries" do
    plan = recovery_plan("retry_fresh_session")

    expect(action_for(plan, retry_budget_available: false)).to eq(:retry_budget_exhausted_plan)
  end

  it "does not execute an operator-only plan" do
    plan = recovery_plan("rebuild_unit", automatic: false)

    expect(action_for(plan)).to eq(:operator_review_retryable_failure)
  end
end
