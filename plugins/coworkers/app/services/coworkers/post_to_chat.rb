module Coworkers
  class PostToChat < Syrus::Host::StepBase
    MESSAGE_ARTIFACT = "coworker_chat_message_id"
    MERGE_ARTIFACT = "coworker_merge_state"

    def self.post_failure!(workflow)
      job = workflow.job
      chat = Coworkers::BackgroundRunDestination.for_workflow!(workflow)
      failed_run = workflow.steps.find_by(kind: "coworker_run")&.runs&.where(state: "failed")&.order(:created_at)&.last
      merge = finalize_once!(chat:, workflow:, source_run: failed_run)
      duration = (failed_run.finished_at - failed_run.started_at).round(1) if failed_run&.started_at && failed_run.finished_at
      summary = summary_for(failed_run, fallback: "Background task failed.")
      task = ScheduledTasks::Task.find_by(id: job.scheduled_task_id)
      target_date = workflow.artifact("journaling_target_on")&.to_date
      repeat_system_failure = task&.system_schedule? && task.last_system_result == "failed" && task.last_system_result_on == target_date

      post_once!(workflow:, chat:, merge:, content: {
        "text" => summary,
        "body_format" => "markdown",
        "background_run" => {
          "job_id" => job.id, "workflow_id" => workflow.id,
          "run_id" => failed_run&.id, "state" => "failed",
          "summary" => summary, "duration_seconds" => duration,
          "cost_usd" => failed_run&.cost_usd&.to_s, "merge_state" => merge.to_s
        }
      })
      enqueue_wake!(chat:, job:, source_run: failed_run, summary:, duration:) unless repeat_system_failure
    end

    def call
      chat = Coworkers::BackgroundRunDestination.for_workflow!(workflow)
      source_run = workflow.steps.find_by!(kind: "coworker_run").runs.where(state: "succeeded").order(:created_at).last!
      summary = self.class.summary_for(source_run, fallback: "Background task completed.")
      merge = self.class.finalize_once!(chat:, workflow:, source_run:, path: workspace.path)
      return if merge == :pending_resolution

      if (task = ScheduledTasks::Task.find_by(id: job.scheduled_task_id))&.system_key == Coworkers::SystemSchedules::JOURNALING
        date = workflow.artifact("journaling_target_on")&.to_date
        task.record_system_result!(date:, result: "journaled") if date
        return
      end
      duration = (source_run.finished_at - source_run.started_at).round(1) if source_run.started_at && source_run.finished_at

      self.class.post_once!(workflow:, chat:, merge:, content: {
        "text" => summary,
        "body_format" => "markdown",
        "background_run" => {
          "job_id" => job.id, "workflow_id" => workflow.id,
          "run_id" => source_run.id, "state" => source_run.state,
          "summary" => summary, "duration_seconds" => duration,
          "cost_usd" => source_run.cost_usd&.to_s, "merge_state" => merge.to_s
        }
      })
      self.class.enqueue_wake!(chat:, job:, source_run:, summary:, duration:)
    end

    def self.post_once!(workflow:, chat:, merge:, content:)
      workflow.class.transaction do
        locked = workflow.class.lock.find(workflow.id)
        return chat.messages.find_by(id: locked.artifact(MESSAGE_ARTIFACT)) if locked.artifact(MESSAGE_ARTIFACT).present?

        message = chat.messages.create!(role: "assistant", content:, skip_turn_trigger: true)
        locked.set_artifact!(MESSAGE_ARTIFACT, message.id)
        locked.set_artifact!(MERGE_ARTIFACT, merge.to_s)
        message
      end
    end

    def self.finalize_once!(chat:, workflow:, source_run:, path: nil)
      workflow.class.transaction do
        locked = workflow.class.lock.find(workflow.id)
        recorded = locked.artifact(MERGE_ARTIFACT).presence
        next recorded.to_sym if recorded

        merge = finalize_workspace!(chat:, workflow: locked, source_run:, path:)
        locked.set_artifact!(MERGE_ARTIFACT, merge.to_s)
        merge
      end
    end

    def self.finalize_workspace!(chat:, workflow:, source_run:, path: nil)
      return :unavailable unless source_run

      path ||= Syrus::Host::StepWorkspace.for(source_run.step, run: source_run).path
      Coworkers::ChatWorkspaceLifecycle.new(chat).finalize_background!(path:, workflow:)
    end

    def self.enqueue_wake!(chat:, job:, source_run:, summary:, duration:)
      task = ScheduledTasks::Task.find_by(id: job.scheduled_task_id)
      if task.nil? && source_run && source_run.workflow.artifact("coworker_one_off_after_run") == "wake"
        return enqueue_one_off_wake!(chat:, source_run:, summary:, duration:)
      end
      return if task&.system_schedule?
      return unless task && source_run

      Coworkers::AfterRunPolicy.for(task.after_run).enqueue!(chat:, task:, source_run:, summary:, duration:)
    end

    def self.enqueue_one_off_wake!(chat:, source_run:, summary:, duration:)
      queued = false
      Syrus::Host::Record.transaction do
        claimed = Syrus::Host::Runs.where(id: source_run.id, coworker_wake_enqueued_at: nil)
          .update_all(coworker_wake_enqueued_at: Time.current, updated_at: Time.current)
        next unless claimed == 1
        chat.chat_queued_messages.create!(content: {
          Syrus::Host::ChatDelivery.internal_role_key => "system",
          "text" => "Your one-off background task finished. Follow up with your owner.",
          "source" => "coworker_one_off_run_followup", "background_run_id" => source_run.id,
          "internal_prompt" => "The one-off background task finished in #{duration || 'unknown'} seconds. Result:\n#{summary}"
        })
        queued = true
      end
      Syrus::Host::ChatDelivery.deliver_next_if_idle!(chat) if queued
      queued
    end

    def self.summary_for(source_run, fallback:)
      return fallback unless source_run
      return source_run.agent_summary if source_run.agent_summary.present?

      message = Array(source_run.provider_session&.normalized_messages).reverse.find do |candidate|
        candidate["role"] == "assistant" && candidate["sidechain"] != true && candidate["content"].to_s.present?
      end
      message&.fetch("content", nil).to_s.strip.presence || fallback
    end
  end
end
