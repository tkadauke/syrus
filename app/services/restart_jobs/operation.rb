module RestartJobs
  class Operation
    def self.preflight(job)
      return "A Run is already in progress." if job.active_runtime_work?
      return "Backlog Jobs cannot be restarted." if job.backlog?
      return "Scheduled Jobs cannot be restarted." if job.cron?
      return "Jobs completed without changes cannot be restarted." if job.no_change_needed?
      return if job.closed? && job.infrastructure?
      return "Only failed Jobs without another repair can be restarted." unless job.failed?
      return "Retry the failed landing instead." if job.landing_failure_reason.present?

      availability = Repairs::Availability.new(job)
      return "Retry the failed step instead." if availability.retry_step.available?
      return "Start a new attempt instead." if availability.new_attempt.available?

      nil
    end

    def initialize(job:, user:)
      @job = job
      @user = user
    end

    def call
      Job.transaction do
        job.epic&.lock!
        job.lock!
        refusal = self.class.preflight(job)
        raise ArgumentError, refusal if refusal

        job.cancel_active_execution! if job.open?
        skip_prepare = job.sync_skip_prepare_from_source!
        replacement = user.jobs.create!(replacement_attributes(skip_prepare:))
        replacement.advance_after_triage! if replacement.may_advance_after_triage?
        job.close_with_reason!("superseded", references: [ replacement ]) if job.open?
        job.dependent_links.find_each { |dependency| dependency.update!(depends_on_job: replacement) }
        replacement
      end
    end

    private

    attr_reader :job, :user

    def replacement_attributes(skip_prepare:)
      {
        repository: job.repository,
        issue_number: job.issue_number,
        skip_prepare:,
        kind: job.kind,
        investigation: job.investigation?,
        skill_name: job.skill_name,
        skill_args: job.skill_args,
        system_kind: job.system_kind,
        agent_provider: job.workflow_agent_provider,
        job_provider_setting: job.job_provider_setting,
        model: job.model,
        effort_level: job.effort_level,
        target_branch: job.target_branch,
        delivery_track: job.delivery_track,
        epic: job.epic,
        planned_execution_project_label: job.planned_execution_project_label,
        planned_execution_target_label: job.planned_execution_target_label,
        planned_execution_capabilities: job.planned_execution_capabilities,
        planned_execution_source: job.planned_execution_source
      }.tap do |attributes|
        attributes.merge!(issue_title: job.issue_title, issue_body: job.issue_body) if job.direct?
      end
    end
  end
end
