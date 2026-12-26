require "rails_helper"

# Conformance (formal/ORACLE.md): formal/fixtures/retry_offer.json exhausts the
# Boolean facts read by App::RetryState. The executor answer is composed from
# the same preflight and resume-eligibility results that RetryState calls.
RSpec.describe "RetryOffer model conformance" do
  cases = FormalConformance.cases("retry_offer")

  it "covers every Boolean input" do
    expect(cases.size).to eq(2048)
  end

  cases.each_with_index do |example, number|
    it "case #{number}: agrees with RetryState and the executor gates" do
      job = instance_double(Job, open?: example.fetch("job_open"))
      workflow = example["failed_workflow"] ? instance_double(
        Workflow, failed?: true, retry_available?: example.fetch("retry_available")
      ) : nil
      run = instance_double(Run, failed?: example.fetch("failed_run"))
      states = [
        App::RetryState.new(job, latest_workflow: workflow, latest_run: run,
          any_active_run: example.fetch("active_run")),
        App::RetryState.new(job, latest_workflow: workflow,
          latest_workflow_is_latest: example.fetch("retry_available"), latest_run: run,
          any_active_run: example.fetch("active_run"))
      ]
      states.each do |state|
        allow(state).to receive(:first_present).and_return(example.fetch("stored_allows") ? nil : false)
        allow(state).to receive(:auto_retry_exhausted?).and_return(example.fetch("exhausted"))
        allow(state).to receive(:non_retryable_failure?).and_return(example.fetch("non_retryable"))
      end

      blocker = example["preflight_clear"] ? nil : RetryFailedStepEnqueuer::Blocker.new(
        reason_code: "active_work_lock", workflow_id: 1, workflow_slug: nil, work_unit_id: 1
      )
      step = example["failed_step"] ? instance_double(Step, kind: "implement") : nil
      remediation = instance_double(Remediation, resume_step?: example.fetch("resume_eligible"), rebuild_unit?: false,
        restart_workflow?: false, action: :fail)
      eligibility = RetryFailedStepEnqueuer::ResumeEligibility.new(step:, source_step: step, remediation:)
      allow(RetryFailedStepEnqueuer).to receive(:preflight).with(workflow:).and_return(blocker) if workflow
      allow(RetryFailedStepEnqueuer).to receive(:failed_step_for).with(workflow).and_return(step) if workflow
      if workflow && step
        allow(RetryFailedStepEnqueuer).to receive(:resume_eligibility)
          .with(workflow:, failed_step: step).and_return(eligibility)
      end

      executor_accepts = workflow.present? && workflow.retry_available? && blocker.nil? && step.present? && eligibility.eligible?

      states.each { |state| expect(state.send(:retryable?)).to eq(example.fetch("retryable")) }
      expect(executor_accepts).to eq(example.fetch("executor_accepts"))
    end
  end
end
