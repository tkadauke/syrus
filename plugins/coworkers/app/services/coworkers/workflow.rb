module Coworkers
  class Workflow < Syrus::Host::WorkflowBase
    steps :prepare, :coworker_run, :post_to_chat, :auto_close

    def self.trigger_kind = "coworker_run"
    def self.queue_name = :runs

    def self.instantiate(job:, artifacts: nil, **options)
      coworker = Coworkers::Coworker.find(job.origin_id)
      branch_artifact = { Syrus::Host::WorkflowWorkspace::REQUIRED_BRANCH_ARTIFACT => "coworkers/#{coworker.handle}" }
      super(job:, artifacts: branch_artifact.merge(artifacts.to_h), **options)
    end

    def self.after_fail(workflow)
      if Coworkers::BackgroundRunDestination.one_off?(workflow) || workflow.steps.where(kind: "coworker_run", state: "failed").exists?
        Coworkers::PostToChat.post_failure!(workflow)
      end
      task = scheduled_task_for(workflow)
      task&.record_failure!
      if task&.system_key == Coworkers::SystemSchedules::JOURNALING
        date = workflow.artifact("journaling_target_on")&.to_date
        if date
          reason = workflow.failure_reason
          task.record_system_result!(date:, result: "failed", reason: reason)
          Coworkers::JournalingFailureAlert.call(task:, date:, reason:)
        end
        enqueue_journaling_catch_up(workflow, task, date)
      end
    ensure
      close_anchor_job!(workflow)
    end

    def self.after_success(workflow)
      task = scheduled_task_for(workflow)
      task&.record_success!
      if task&.system_key == Coworkers::SystemSchedules::JOURNALING
        enqueue_journaling_catch_up(workflow, task, workflow.artifact("journaling_target_on")&.to_date)
      end
    end

    private_class_method def self.enqueue_journaling_catch_up(workflow, task, date)
      remaining = workflow.artifact("journaling_catch_up_remaining").to_i
      return unless date && remaining.positive?

      Coworkers::JournalingCatchUpJob.perform_later(task.id, date.iso8601, remaining)
    end

    private_class_method def self.close_anchor_job!(workflow)
      Syrus::Host::ActivityRecords.state_transitions.with_source("system") do
        workflow.job.close_with_reason!(workflow.job.kind) if workflow.job.may_close?
      end
    end

    private_class_method def self.scheduled_task_for(workflow)
      return if workflow.job.scheduled_task_id.blank?

      ScheduledTasks::Task.find_by(id: workflow.job.scheduled_task_id)
    end
  end
end
