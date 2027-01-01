require "rails_helper"

# Regression: a Step blocked on a question cancelled the queued Steps behind
# it, then succeeded into that cancelled tail once answered. The Workflow
# failed with an uncleared retry barrier, no failed Step and an
# operator-only recovery, so only a new workflow attempt could continue it.
RSpec.describe "Recovering a workflow whose tail a block cancelled" do
  let_it_be(:user) { Factories.user }
  let_it_be(:run) { Factories.job(user: user).initial_run }
  let(:step) { run.step }
  let(:workflow) { run.workflow }

  before do
    run.job.update_columns(state: "failed")
    workflow.update_columns(state: "running", started_at: 5.minutes.ago)
    step.update_columns(state: "blocked", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
    run.update_columns(state: "blocked", started_at: 5.minutes.ago, finished_at: 4.minutes.ago)
    Steps::LifecyclePropagation.blocked!(step)
    step.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    run.update_columns(state: "succeeded", finished_at: 1.minute.ago)
    workflow.update_columns(state: "failed", finished_at: 1.minute.ago, cleaned_up_at: nil,
      failure_reason: "uncleared_retry_until_barrier_after_success")
  end

  it "resumes from the earliest Step the block cancelled" do
    first_cancelled = step.reload.next_step
    expect(first_cancelled).to be_cancelled

    expect(Recovery::Plan.for(workflow.reload)).to have_attributes(kind: "cancelled_tail", step: first_cancelled)
    result = RetryFailedStepEnqueuer.call(workflow:)

    expect(result).to be_success
    expect(result.step).to eq(first_cancelled)
    expect(first_cancelled.reload).to be_queued
  end
end
