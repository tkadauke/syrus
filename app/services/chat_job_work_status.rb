# Both chat surfaces supplement the shared classifier with dependency and
# auto-merge evidence, even before a blocker is recorded on the Job.
class ChatJobWorkStatus
  def initialize(jobs)
    queued_ids = jobs.select(&:queued?).map(&:id)
    @failed_dependencies = JobDependency.where(job_id: queued_ids).includes(:depends_on_job, :depends_on_epic)
      .select(&:dependency_terminal_unsuccessful_for_execution?).map(&:job_id).to_set

    landing_ids = jobs.select { |job| job.approved? || job.landing? }.map(&:id)
    @latest_merge_states = Workflow.where(job_id: landing_ids, trigger_kind: "auto_merge")
      .order(:job_id, :created_at, :id).pluck(:job_id, :state).to_h
  end

  def for(job, workflow:)
    if @latest_merge_states[job.id] == "failed"
      return App::WorkStatus.classify(job.state, blocker: "landing_failed")
    end

    App::WorkStatus.job(job, workflow:, blocked_reason: ("dependency_failed" if @failed_dependencies.include?(job.id)))
  end
end
