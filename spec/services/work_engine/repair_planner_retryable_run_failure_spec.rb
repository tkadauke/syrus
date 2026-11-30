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

  it "rebuilds a work unit without consuming the ordinary run retry budget" do
    plan = recovery_plan("rebuild_unit")

    expect(action_for(plan, retry_budget_available: false)).to eq(:rebuild_work_unit)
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
