require "rails_helper"

RSpec.describe App::RetryState do
  describe ".for" do
    it "does not report an old failed workflow while a newer workflow is active" do
      job = Factories.job
      failed_workflow = job.latest_workflow
      failed_workflow.update!(
        state: "failed",
        artifacts: { "failure_classification" => "git_failure" },
        failure_count: 1,
        finished_at: 10.minutes.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 10.minutes.ago)

      active_workflow = Workflow.create!(
        job: job,
        trigger_kind: "auto_merge",
        state: "running",
        started_at: 1.minute.ago
      )
      active_step = Step.create!(
        workflow: active_workflow,
        kind: "grader",
        position: 0,
        state: "running",
        started_at: 1.minute.ago
      )
      active_run = Run.create!(
        job: job,
        step: active_step,
        trigger_kind: "auto_merge",
        state: "succeeded",
        started_at: 1.minute.ago,
        finished_at: 30.seconds.ago
      )
      active_run.update_columns(state: "running", finished_at: nil)

      expect(described_class.for(job.reload)).to include(
        classification: nil,
        classification_label: "Unclassified",
        retryable: false,
        state_label: "No failure"
      )
    end

    it "does not report an old failed workflow after a newer workflow succeeds" do
      job = Factories.job
      job.latest_workflow.update!(
        state: "failed",
        artifacts: { "failure_classification" => "git_failure" },
        failure_count: 1,
        finished_at: 10.minutes.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 10.minutes.ago)

      succeeded_workflow = Workflow.create!(
        job: job,
        trigger_kind: "rebase",
        state: "succeeded",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      succeeded_step = Step.create!(
        workflow: succeeded_workflow,
        kind: "auto_rebase",
        position: 0,
        state: "succeeded",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )
      Run.create!(
        job: job,
        step: succeeded_step,
        trigger_kind: "rebase",
        state: "succeeded",
        started_at: 2.minutes.ago,
        finished_at: 1.minute.ago
      )

      expect(described_class.for(job.reload)).to include(
        classification: nil,
        classification_label: "Unclassified",
        retryable: false,
        state_label: "No failure"
      )
    end

    it "reports the latest failed workflow when it is still the current attempt" do
      job = Factories.job
      job.latest_workflow.update!(
        state: "failed",
        artifacts: { "failure_classification" => "git_failure" },
        failure_count: 1,
        finished_at: 1.minute.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      job.initial_run.step.update_columns(state: "failed")

      expect(described_class.for(job.reload)).to include(
        classification: "git_failure",
        classification_label: "Git failure",
        retryable: true,
        state_label: "Retryable failure"
      )
    end

    it "does not offer a step retry for a failed Run whose Workflow is not failed" do
      job = instance_double(Job, open?: true)
      workflow = instance_double(Workflow, failed?: false)
      run = instance_double(Run, failed?: true)
      state = described_class.new(job, latest_workflow: workflow, latest_run: run, any_active_run: false)
      allow(state).to receive(:auto_retry_exhausted?).and_return(false)
      allow(state).to receive(:non_retryable_failure?).and_return(false)

      expect(state.send(:retryable?)).to be(false)
    end

    it "does not offer a step retry after the failed Workflow workspace was cleaned up" do
      job = Factories.job
      job.latest_workflow.update!(
        state: "failed",
        artifacts: { "failure_classification" => "git_failure" },
        failure_count: 1,
        finished_at: 1.minute.ago,
        cleaned_up_at: 30.seconds.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      job.initial_run.step.update_columns(state: "failed")

      expect(described_class.for(job.reload)).to include(
        retryable: false,
        state_label: "Waiting for operator"
      )
    end

    it "does not report a failed workflow retryable while active WorkUnit ownership exists" do
      job = Factories.job
      job.latest_workflow.update!(
        state: "failed",
        artifacts: { "failure_classification" => "git_failure" },
        failure_count: 1,
        finished_at: 1.minute.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      intent = WorkIntent.create!(
        kind: "chat_feedback",
        state: "requested",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id,
        actor: job.user,
        source_type: "spec"
      )
      unit = WorkUnit.create!(
        work_intent: intent,
        kind: "chat_feedback",
        state: "running",
        repository: job.repository,
        scope_type: "job",
        scope_id: job.id
      )
      unit.work_unit_members.create!(job: job, role: "primary")

      expect(described_class.for(job.reload)).to include(
        classification: "git_failure",
        classification_label: "Git failure",
        retryable: false,
        state_label: "Waiting for operator"
      )
    end

    it "does not call rebase-cap landing failures retryable" do
      job = Factories.job
      workflow = job.latest_workflow
      reason = 'Steps::Base::StepFailed: auto_merge: PR mergeable_state is "dirty" and rebase cap reached'

      job.update!(state: "implemented", landing_failure_reason: reason)
      workflow.update!(
        state: "failed",
        failure_reason: reason,
        artifacts: { "failure_reason" => reason },
        failure_count: 1,
        finished_at: 1.minute.ago
      )
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      job.initial_run.create_run_diagnostic!(
        error_class: "Steps::Base::StepFailed",
        error_message: reason
      )
      (job.initial_run.reload.run_failure_classification || job.initial_run.build_run_failure_classification).update!(
        classification: "merge_train_rebase_cap", retryable: false, confidence: 1.0,
        reason: "rebase cap reached", classified_at: Time.current
      )

      expect(described_class.for(job.reload)).to include(
        classification: "non_retryable_failure",
        classification_label: "Non retryable failure",
        retryable: false,
        state_label: "Waiting for operator"
      )
    end

    it "does not decide retryability from failure text" do
      job = Factories.job
      reason = 'auto_merge: PR is dirty and rebase cap reached'
      job.latest_workflow.update!(state: "failed", failure_reason: reason, failure_count: 1, finished_at: 1.minute.ago)
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      job.initial_run.create_run_diagnostic!(error_class: "Steps::Base::StepFailed", error_message: reason)
      job.initial_run.step.update_columns(state: "failed")

      state = described_class.for(job.reload)
      expect(state[:classification]).not_to eq("non_retryable_failure")
      expect(state[:classification_label]).to eq("Unclassified")
    end

    it "exposes the executor's active-work blocker and withholds retry" do
      job = Factories.job
      job.latest_workflow.update!(state: "failed", artifacts: { "failure_classification" => "git_failure" }, failure_count: 1, finished_at: 1.minute.ago)
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      blocker = RetryFailedStepEnqueuer::Blocker.new(
        reason_code: "active_work_lock", workflow_id: 9, workflow_slug: "WF-9", work_unit_id: nil
      )
      allow(RetryFailedStepEnqueuer).to receive(:preflight).and_return(blocker)

      state = described_class.for(job.reload)

      expect(state[:retryable]).to be(false)
      expect(state[:retry_blocker]).to include(reason_code: "active_work_lock", message: "Available after WF-9 finishes.")
    end

    it "withholds retry when the executor says the step cannot be resumed" do
      job = Factories.job
      job.latest_workflow.update!(state: "failed", artifacts: { "failure_classification" => "git_failure" }, failure_count: 1, finished_at: 1.minute.ago)
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      allow_any_instance_of(described_class).to receive(:retry_unavailable_message).and_return("cannot be resumed in place")

      state = described_class.for(job.reload)

      expect(state[:retryable]).to be(false)
      expect(state[:retry_unavailable_message]).to eq("cannot be resumed in place")
    end

    it "gates an explicit failure_retryable: true through the executor checks" do
      job = Factories.job
      job.latest_workflow.update!(state: "failed", artifacts: { "failure_retryable" => true }, failure_count: 1, finished_at: 1.minute.ago)
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      allow(RetryFailedStepEnqueuer).to receive(:preflight).and_return(
        RetryFailedStepEnqueuer::Blocker.new(reason_code: "active_work_lock", workflow_id: 9, workflow_slug: "WF-9", work_unit_id: nil)
      )

      expect(described_class.for(job.reload)).to include(retryable: false)
    end

    it "reports no retryable step when the executor finds no failed step" do
      job = Factories.job
      job.latest_workflow.update!(state: "failed", artifacts: { "failure_retryable" => true }, failure_count: 1, finished_at: 1.minute.ago)
      job.initial_run.update_columns(state: "failed", finished_at: 1.minute.ago)
      allow(RetryFailedStepEnqueuer).to receive(:failed_step_for).and_return(nil)

      expect(described_class.for(job.reload)).to include(retryable: false, retry_unavailable_message: "No failed step to retry.")
    end
  end
end
