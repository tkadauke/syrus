require "rails_helper"

RSpec.describe WorkEngine::ReconcileJob do
  before { allow(Rails).to receive(:cache).and_return(ActiveSupport::Cache::MemoryStore.new) }

  def requested_intent(job)
    WorkIntent.create!(
      kind: "initial", state: "requested", repository: job.repository,
      scope_type: "job", scope_id: job.id, actor: job.user, source_type: "spec"
    )
  end

  it "always executes safe repairs" do
    workflow, other = 2.times.map do
      workflow = Factories.job.latest_workflow
      workflow.steps.delete_all
      workflow.update!(state: "running", started_at: (WorkEngine::Reconciler::ORPHAN_RUN_GRACE_PERIOD * 2).ago)
      completed = workflow.steps.create!(kind: "implement", position: 0, state: "succeeded")
      cancelled = workflow.steps.create!(kind: "pr_open", position: 1, state: "cancelled", cancellation_reason: "upstream_step_cancelled")
      completed.update!(next_step: cancelled)
      workflow
    end

    result = described_class.perform_now(source: "spec", workflow_id: workflow.id)

    expect(result.source).to eq("spec")
    expect(workflow.reload).to have_attributes(state: "failed", failure_reason: "no_runnable_steps_after_cancellation")
    expect(other.reload).to be_running
  end

  it "writes Admin::StuckItemsCache for global reconciler runs" do
    result = described_class.perform_now(source: "spec")

    expect(Admin::StuckItemsCache.read.captured_at).to be_within(1.second).of(result.captured_at)
  end

  it "does not write Admin::StuckItemsCache for scoped reconciler runs" do
    expect { described_class.perform_now(source: "spec", job_id: 1) }
      .not_to change { Admin::StuckItemsCache.read }
  end

  it "scopes repairs by WorkIntent without refreshing global stuck cache" do
    intent = requested_intent(Factories.job_record)
    other = requested_intent(Factories.job_record)

    expect { described_class.perform_now(source: "spec", work_intent_id: intent.id) }
      .not_to change { Admin::StuckItemsCache.read }
    expect(intent.work_units.sole.workflow).to be_present
    expect(other.work_units).to be_empty
  end

  it "keeps legacy Reconciler.request payloads unchanged unless an intent is scoped" do
    job = Factories.job_record
    intent = requested_intent(job)

    expect {
      WorkEngine::Reconciler.request(source: "spec", job: job)
    }.to have_enqueued_job(described_class).with(
      source: "spec",
      job_id: job.id,
      workflow_id: nil,
      run_id: nil
    )

    expect {
      WorkEngine::Reconciler.request(source: "spec", work_intent: intent)
    }.to have_enqueued_job(described_class).with(
      source: "spec",
      job_id: nil,
      workflow_id: nil,
      run_id: nil,
      work_intent_id: intent.id
    )
  end
end
