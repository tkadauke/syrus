class ChatJobOutcome
  Outcome = Data.define(:kind, :severity, :subject, :summary)

  def self.for(job:, transition:)
    new(job:, transition:).outcome
  end

  def self.publish!(job:, transition:)
    outcome = self.for(job:, transition:)
    return [] unless outcome

    ChatWorkEvents.publish!(
      kind: outcome.kind,
      severity: outcome.severity,
      subject: outcome.subject,
      repository: job.repository,
      job: job,
      summary: outcome.summary,
      details: {
        "job_id" => job.id,
        "job_slug" => job.slug,
        "from_state" => transition.from_state,
        "to_state" => transition.to_state,
        "closure_reason" => job.closure_reason,
        "landing_failure_reason" => job.landing_failure_reason,
        "landing_failure_code" => job.landing_failure_code,
        "state_transition_id" => transition.id,
        "state_transition_source" => transition.source,
        "state_transition_reason_key" => transition.metadata.to_h["reason_key"],
        "state_transition_repair_action" => transition.metadata.to_h["repair_action"]
      }.compact,
      dedupe_key: "job-transition:#{transition.id}",
      deterministic: true
    )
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
