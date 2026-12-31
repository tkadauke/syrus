require "rails_helper"

RSpec.describe App::RetryState do
  describe ".for" do
    it "does not report an old failed workflow while a newer workflow is active" do
      job = Factories.job_with_run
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
      job = Factories.job_with_run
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
      job = Factories.job_with_run(
        workflow_attrs: { state: "running" }, step_attrs: { state: "failed" }, run_attrs: { state: "failed" }
      )

      expect(described_class.for(job, any_active_run: false)).to include(retryable: false)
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

    def failed_job(artifacts:, details: {})
      Factories.job_with_run(
        workflow_attrs: { state: "failed", artifacts:, failure_count: 1, finished_at: 1.minute.ago },
        step_attrs: { state: "failed", details: }, run_attrs: { state: "failed", finished_at: 1.minute.ago }
      )
    end

    def lock_job(job)
      owner = Factories.job_record(user: job.user, repository: job.repository)
      workflow = owner.workflows.create!(trigger_kind: "initial", state: "running")
      unit = attach_work_unit(workflow)
      unit.work_unit_locks.create!(lock_key: "job:#{job.id}")
      unit
    end

    it "exposes the executor's active-work blocker and withholds retry" do
      job = failed_job(artifacts: { "failure_classification" => "git_failure" })
      owner = lock_job(job)

      state = described_class.for(job.reload)

      expect(state[:retryable]).to be(false)
      expect(state[:retry_blocker]).to include(
        reason_code: "active_work_lock", workflow_id: owner.workflow_id, work_unit_id: owner.id,
        message: a_string_including(owner.workflow.slug)
      )
    end

    it "withholds retry when the executor says the step cannot be resumed" do
      job = failed_job(artifacts: { "failure_classification" => "git_failure" }, details: { "remediation" => "restart_workflow" })
      workflow = job.latest_workflow
      eligibility = RetryFailedStepEnqueuer.resume_eligibility(workflow:, failed_step: workflow.steps.sole)

      expect(eligibility).not_to be_eligible
      expect(described_class.for(job)).to include(retryable: false, retry_unavailable_message: eligibility.message)
    end

    it "gates an explicit failure_retryable: true through the executor checks" do
      job = failed_job(artifacts: { "failure_retryable" => true })
      expect(described_class.for(job)).to include(retryable: true)

      lock_job(job)

      expect(described_class.for(job.reload)).to include(retryable: false, retry_blocker: include(reason_code: "active_work_lock"))
    end

    it "reports no retryable step when the executor finds no failed step" do
      job = failed_job(artifacts: { "failure_retryable" => true })
      job.latest_workflow.steps.sole.update!(state: "succeeded")

      expect(described_class.for(job.reload)).to include(retryable: false, retry_unavailable_message: "No failed step to retry.")
    end
  end
end
