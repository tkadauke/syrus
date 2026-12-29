class RecheckAgentJob < ApplicationJob
  queue_as :runs

  def perform(probe_id, actor_id, origin)
    probe = ProviderProbe.find(probe_id)
    return unless probe.state == "queued"
    source = Run.find(probe.details.fetch("source_run_id"))
    Job.transaction do
      Lineage.lock!(source)
      probe.lock!
      return unless probe.state == "queued"

      unless source.artifacts.to_h["retry_probe_id"] == probe.id && source.user_id == probe.user_id
        return finish(probe, "provider_error", "stale_choice")
      end

      probe.update!(state: "running", started_at: Time.current)
    end
    claimed = true
    workflow = source.step.workflow
    job = workflow.job
    actor = User.find(actor_id)
    choice = probe.details.fetch("retry_choice")
    mode = RetryJobs::Modes::AgentRetry.new(job:, source_workflow_id: workflow.id, choice:, actor:)
    unless JobPolicy.new(actor, job).manage_execution? && mode.preflight.eligible? && mode.probe?
      return finish(probe, "provider_error", "stale_choice")
    end

    request = ProviderProbes::Request.new(probe:, account: source.provider_account || source.user.default_provider_account(probe.provider))
    result = AgentProviders.for(probe.provider).probe(request)
    finish(probe, result.code, result.provider_error_code)
    return unless result.code == "passed"

    Job.transaction do
      Lineage.lock!(workflow)
      return unless workflow.failed? && JobPolicy.new(actor, job).manage_execution?

      RecoveryInterventions::Perform.call(job:, source_workflow: workflow, action: mode.recovery_action,
        mode: "agent_retry", actor_type: "operator", actor:, origin:, reason: "recheck_external") do
        mode.execute(probe:)
      end
    end
  rescue StandardError
    finish(probe, "provider_error", "probe_exception") if claimed && probe.state == "running"
    raise
  end

  private

  def finish(probe, code, error)
    probe.update!(state: "completed", result_code: code, provider_error_code: error, finished_at: Time.current)
  end
end
