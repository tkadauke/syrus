class BranchDivergenceRecoveryJob < ApplicationJob
  queue_as :merges

  limits_concurrency to: 1, key: ->(workflow_id, _user_id, *) { "branch-divergence-recovery:#{workflow_id}" }

  def perform(workflow_id, user_id, review_id = nil)
    workflow = Workflow.includes(:job).find_by(id: workflow_id)
    user = User.find_by(id: user_id)
    return unless workflow && user

    if review_id
      action = ChatPendingAction.find_by!(id: review_id, user:, action: "replace_pr_branch_with_workflow_output")
      Actions::RecoveryRequest.revalidate!(action)
      raise Actions::RecoveryRequest::Stale unless action.payload["workflow_id"] == workflow.id
      reviewed_sha = action.payload.fetch("evidence").fetch("workflow_local_sha")
      path = WorkflowWorkspace.path_for(workflow)
      if path.directory?
        local = GitRunner.new.run("rev-parse", "HEAD", chdir: path.to_s).strip
        raise Actions::RecoveryRequest::Stale unless local == reviewed_sha
      end
    end

    result = BranchDivergenceRecovery.force_push!(workflow:, user:, **(review_id ? { reviewed_sha: } : {}))
    BranchDivergenceRecovery.record_failure!(workflow: workflow, user: user, message: result.error) unless result.success?
  rescue Actions::RecoveryRequest::Stale, PendingActions::PreconditionMoot
    BranchDivergenceRecovery.record_failure!(workflow:, user:, message: I18n.t("recovery_actions.stale"))
  ensure
    broadcast_update(workflow) if workflow
  end

  private

  def broadcast_update(workflow)
    job = workflow.job
    AppEvents.broadcast(
      user: job.user,
      type: "updated",
      resource: "job",
      id: job.id,
      changed: [ "workflows", "runs", "state" ]
    )
  end
end
