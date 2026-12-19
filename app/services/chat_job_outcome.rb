class ChatJobOutcome
  Outcome = Data.define(:kind, :severity, :subject, :summary)

  def self.for(job:, transition:)
    new(job:, transition:).outcome
  end

  def initialize(job:, transition:)
    @job = job
    @transition = transition
  end

  def outcome
    return landing_failure if @transition.from_state == "landing" && @transition.to_state == "implemented" && @job.landing_failure_reason.present?
    return Outcome.new("job_implemented", "info", "Job implemented", "#{@job.slug} is ready for review.") if @transition.to_state == "implemented"
    return Outcome.new("job_failed", "critical", "Implementation failed", "#{@job.slug} failed.") if @transition.to_state == "failed"
    closed_outcome if @transition.to_state == "closed"
  end

  private

  def landing_failure
    Outcome.new("job_landing_failed", "warning", "Landing failed", "#{@job.slug} returned to review after landing failed: #{@job.landing_failure_reason}")
  end

  def closed_outcome
    if @job.closure_reason.in?(%w[pr_merged external_pr_merged])
      Outcome.new("job_landed", "info", "Job landed", "#{@job.slug} landed successfully.")
    elsif !Job::SUCCESSFUL_CLOSURE_REASONS.include?(@job.closure_reason)
      Outcome.new("job_closed_abnormally", "warning", "Job closed", "#{@job.slug} closed with #{@job.closure_reason.presence || 'no reason'}.")
    end
  end
end
