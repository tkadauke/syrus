require "rails_helper"

# Regression: artifact storage throttled for about two hours. An implement
# step failed twice in place, and its retry failed twice more, within a
# quarter of an hour. Counted toward the identical-failure budget, those four
# failures held the Job for an operator (operator_review_retry_budget_exhausted)
# while the outage was still young. An outage is retried on its time-based
# backoff instead.
RSpec.describe WorkEngine::Reconciler do
  let(:job) { Factories.job_record(state: "failed") }

  def failed_attempt(trigger_kind:, finished_at:)
    workflow = Workflow.create!(job:, user: job.user, trigger_kind:, agent_provider: job.agent_provider,
                                state: "failed", started_at: finished_at - 5.minutes, finished_at:)
    step = workflow.steps.create!(kind: "implement", position: 0, state: "failed", finished_at:)
    runs = [ finished_at - 1.minute, finished_at ].map do |at|
      run = step.runs.create!(job:, user: job.user, trigger_kind:, agent_provider: job.agent_provider,
                              state: "failed", finished_at: at)
      RunDiagnostic.create!(run:, error_class: "JobAttachmentContext::StorageUnavailable",
                            error_message: "attached file storage is temporarily unavailable")
      RunFailureClassification.find_or_initialize_by(run:)
        .update!(classification: "storage_unavailable", retryable: true, confidence: 1.0, classified_at: at)
      run
    end
    [ workflow, runs.last ]
  end

  it "retries a storage outage that has failed the step more often than the identical-failure budget allows" do
    failed_attempt(trigger_kind: "initial", finished_at: 13.minutes.ago)
    workflow, latest = failed_attempt(trigger_kind: "retry", finished_at: 1.minute.ago)
    expect(Runs::RepeatedFailure.identical_failures(latest)).to be >= Runs::RepeatedFailure::MAX_IDENTICAL_FAILURES
    scope = { source: "spec", job_id: job.id, workflow_id: workflow.id }

    expect(described_class.call(**scope).repair_plans.map(&:action)).not_to include("operator_review_retry_budget_exhausted")
    expect { described_class.call(**scope, execute_repairs: true) }
      .to change { AutoRetryAttempt.where(run: latest, failure_classification: "storage_unavailable").count }.by(1)
  end
end
