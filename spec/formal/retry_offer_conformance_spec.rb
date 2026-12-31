require "rails_helper"

# Conformance (formal/ORACLE.md): formal/fixtures/retry_offer.json exhausts the
# Boolean facts read by App::RetryState. The executor answer is composed from
# the same preflight and resume-eligibility results that RetryState calls.
RSpec.describe "RetryOffer model conformance" do
  cases = FormalConformance.cases("retry_offer")

  it "covers every Boolean input" do
    expect_input_coverage(cases, flags: %w[
      active_run exhausted failed_run failed_step failed_workflow job_open non_retryable
      preflight_clear resume_eligible retry_available stored_allows
    ])
  end

  it "agrees with RetryState and the executor gates for every input" do
    cases.each do |example|
      aggregate_failures(example.inspect) { check_offer(example) }
    end
  end

  def check_offer(example)
    # Each row supplies its own executor answers. Discard the stubs before
    # evaluating the next workflow, including rows without a failed step.
    RSpec::Mocks.with_temporary_scope do
      job = Job.new(state: example.fetch("job_open") ? "failed" : "closed")
      if example.fetch("failed_workflow")
        workflow = Workflow.new(job:, state: "failed")
        allow(workflow).to receive(:latest_for_job?).and_return(example.fetch("retry_available"))
        allow(workflow).to receive(:artifacts).and_return(
          "retryable" => example.fetch("stored_allows").to_s,
          "auto_retry_exhausted" => example.fetch("exhausted").to_s
        )
      end
      run = Run.new(state: example.fetch("failed_run") ? "failed" : "succeeded")
      diagnostic = RunDiagnostic.new(problem_code: example.fetch("non_retryable") ? "git_auth_denied" : "git_transport_transient")
      states = [
        App::RetryState.new(job, latest_workflow: workflow, latest_run: run,
          latest_run_diagnostic: diagnostic, any_active_run: example.fetch("active_run")),
        App::RetryState.new(job, latest_workflow: workflow,
          latest_workflow_is_latest: example.fetch("retry_available"), latest_run: run,
          latest_run_diagnostic: diagnostic, any_active_run: example.fetch("active_run"))
      ]

      blocker = example["preflight_clear"] ? nil : RetryFailedStepEnqueuer::Blocker.new(
        reason_code: "active_work_lock", workflow_id: 1, workflow_slug: nil, work_unit_id: 1
      )
      step = example["failed_step"] ? Step.new(kind: "implement", state: "failed") : nil
      remediation = Remediation.new(example.fetch("resume_eligible") ? :resume_step : :fail, source: :problem_default)
      eligibility = RetryFailedStepEnqueuer::ResumeEligibility.new(step:, source_step: step, remediation:)
      %i[preflight failed_step_for resume_eligibility].each do |method|
        allow(RetryFailedStepEnqueuer).to receive(method).and_call_original
      end
      allow(RetryFailedStepEnqueuer).to receive(:preflight).with(workflow:).and_return(blocker) if workflow
      allow(RetryFailedStepEnqueuer).to receive(:failed_step_for).with(workflow).and_return(step) if workflow
      if workflow && step
        allow(RetryFailedStepEnqueuer).to receive(:resume_eligibility)
          .with(workflow:, failed_step: step).and_return(eligibility)
      end

      executor_accepts = workflow.present? && workflow.retry_available? && blocker.nil? && step.present? && eligibility.eligible?

      states.each { |state| expect(state.as_json.fetch(:retryable)).to eq(example.fetch("retryable")) }
      expect(executor_accepts).to eq(example.fetch("executor_accepts"))
    end
  end
end
