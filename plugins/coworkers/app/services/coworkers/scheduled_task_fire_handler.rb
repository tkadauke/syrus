module Coworkers
  class ScheduledTaskFireHandler < ScheduledTasks::FireHandlers::Base
    # The scheduler claims its occurrence before locking and reloading the
    # task. Carry the manual confirmation across that boundary only.
    class Confirmation < ActiveSupport::CurrentAttributes
      attribute :revision
    end

    def applicable_behaviors = []

    def fire!(now:)
      revision = Confirmation.revision
      coworker = Coworkers::Coworker.lock(revision.present?).find(task.coworker_id)
      if revision && (coworker.state != "active" || Actions.revision(coworker, task) != revision)
        raise Syrus::Host::Actions::Stale
      end
      raise ArgumentError, "scheduled task owner does not own coworker" unless coworker.owner_user_id == task.user_id
      raise ArgumentError, "scheduled task repository is not the coworker's workspace" unless coworker.workspace_repository == task.repository

      system_schedule = task.respond_to?(:system_schedule?) && task.system_schedule?
      if system_schedule
        job = fire_journaling_catch_up!(now:, remaining: Coworkers::SystemSchedules::CATCH_UP_LIMIT)
        return ScheduledTasks::Fire::Result.new(job: nil, skipped: true, reason: "dormant") unless job
        return job
      end

      create_job(coworker:, prompt: task.prompt)
    end

    def fire_journaling_catch_up!(now: Time.current, remaining:, after_date: nil)
      coworker = Coworkers::Coworker.find(task.coworker_id)
      Coworkers::SystemSchedules.record_out_of_window_dates!(task, now: now)
      dates = Coworkers::SystemSchedules.target_dates(task, now: now)
      dates = dates.select { |date| date > after_date } if after_date
      dates.first(remaining).each_with_index do |date, index|
        activity = Coworkers::JournalingActivity.new(coworker:, date:)
        unless activity.active?
          task.record_system_result!(date:, result: "skipped", reason: "dormant")
          next
        end
        left = remaining - index - 1
        return create_job(coworker:, prompt: task.prompt_for(target_date: date), target_date: date,
                          catch_up_remaining: left)
      end
      nil
    end

    private

    def create_job(coworker:, prompt:, target_date: nil, catch_up_remaining: nil)
      Coworkers::OperationLock.with(coworker, wait: 30) do
        coworker.reload
        launch_job(coworker:, prompt:, target_date:, catch_up_remaining:)
      end
    end

    def launch_job(coworker:, prompt:, target_date:, catch_up_remaining:)
      return unless coworker.state == "active"

      job = Syrus::Host::Jobs.create!(
        user: task.user,
        repository: task.repository,
        kind: "coworker_task",
        priority: "low",
        scheduled_task_id: task.id,
        origin: "coworkers",
        origin_id: coworker.id.to_s,
        issue_title: "Scheduled coworker task: #{task.name}#{" for #{target_date}" if target_date}",
        issue_body: prompt,
        issue_number: nil,
        **occurrence_job_attributes
      )
      job.advance_after_triage! if job.may_advance_after_triage?
      workflow = Syrus::Host::WorkLauncher.instantiate(kind: "coworker_run", job: job)
      if target_date
        workflow.set_artifact!("journaling_target_on", target_date.iso8601)
        workflow.set_artifact!("journaling_catch_up_remaining", catch_up_remaining)
      end
      Syrus::Host::WorkLauncher.start!(workflow, prompt: prompt)
      job
    end
  end
end
