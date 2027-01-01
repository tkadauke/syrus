# A reviewer that ends its review without a verdict -- it never submitted,
# or it submitted `declined` (Mcp::Tools::ReviewDecline) -- gets the same
# answer when asked again, and the second miss ends a required review. Every
# path that starts the review again therefore asks here first: the immediate
# rerun (StepDispatcher.create_run_and_enqueue) and the failed-step retry
# (RetryFailedStepEnqueuer). The retry goes to another provider the
# review's routing names, when one is usable (ProviderRouting::
# AvailabilitySelector, declined_providers). That no verdict arrived is the
# signal; what the reviewer wrote is never read.
module ReviewDeclineFailover
  def self.selection(step, workflow)
    return if Step::Kind.review_gate_for(step.kind).blank? || workflow.provider_routing_holds.active.exists?

    details = step.details.to_h
    return if details["panel_member"] || details["panel_execution"] || details["reviewer_target"].present?

    # reorder(nil): the runs association orders by created_at, and MySQL
    # refuses DISTINCT with an ORDER BY column outside the select list.
    declined = step.runs.reorder(nil).where(state: "failed").joins(:run_diagnostic)
      .where(run_diagnostics: { problem_code: Steps::AdversarialReview::MISSING_TOOL_CALL_PROBLEM_CODE })
      .distinct.pluck(:agent_provider).compact
    return if declined.empty?

    selection = ProviderRouting::AvailabilitySelector.call(
      job: workflow.job, task_key: step.kind, trigger: StepDispatcher.provider_invocation_for(step),
      workflow_trigger_kind: workflow.trigger_kind, workflow:, declined_providers: declined,
      original_candidate: ProviderRouting::AvailabilitySelector.candidate(provider: workflow.agent_provider)
    )
    candidate = selection.candidate
    selection if candidate && !selection.held? && !declined.include?(candidate.provider)
  end

  def self.log!(run, step, declined_from:)
    JobLog.append!(run:, kind: "system",
      chunk: "#{step.kind}: #{declined_from} ended the review without a verdict; this retry runs on #{run.agent_provider}")
  end
end
