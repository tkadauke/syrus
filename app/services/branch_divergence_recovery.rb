class BranchDivergenceRecovery
  Result = Data.define(:error) do
    def success? = error.blank?
  end

  def self.force_push!(...) = new(...).force_push!
  def self.mark_force_push_pending!(...) = new(...).mark_force_push_pending!
  def self.record_failure!(workflow:, user:, message:) = new(workflow: workflow, user: user).record_failure!(message: message)
  def self.discard!(...) = new(...).discard!
  def self.discard_superseded!(workflow:) = new(workflow: workflow, user: nil).discard_superseded!
  def self.retry_from_current_pr_branch!(workflow:, user:, cancel_stale_retry_workflows: true)
    new(workflow: workflow, user: user).retry_from_current_pr_branch!(cancel_stale_retry_workflows: cancel_stale_retry_workflows)
  end
  def self.adopt_current_pr_head!(...) = new(...).adopt_current_pr_head!

  def initialize(workflow:, user:, reviewed_sha: nil)
    @reviewed_sha = reviewed_sha
    @workflow = workflow
    @job = workflow.job
    @user = user
  end

  def force_push!
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence
    return failure("Unapprove before replacing the PR branch.") if job.approved? || job.landing?
    return failure("Closed Jobs cannot replace PR branches.") if job.closed?
    return failure("Cannot safely force-push without the observed remote branch SHA.") if remote_sha.blank?

    if @reviewed_sha && !@reviewed_sha.match?(/\A[0-9a-f]{40}\z/)
      return failure(I18n.t("recovery_actions.stale"))
    end
    if workspace_path.directory?
      push_from_workspace!
    elsif publishable_checkpoint
      return failure(I18n.t("recovery_actions.stale")) if @reviewed_sha && publishable_checkpoint.commit_sha != @reviewed_sha
      # The workflow's commit is already on the remote as a checkpoint ref, so
      # republishing the branch is a pure ref update and needs no clone. This
      # is the common case rather than the exotic one: workspaces are
      # node-local while this action runs on whichever worker is free, so
      # requiring the workspace made the button fail based on nothing more
      # than which pod picked up the job.
      push_from_checkpoint!(publishable_checkpoint)
    else
      return failure(workspace_unavailable_message)
    end

    record_recovery!("force_pushed")
    restore_job_to_implemented_if_possible!
    Result.new(error: nil)
  rescue GitRunner::GitError => e
    failure("Force-push failed: #{e.message}")
  rescue GithubClient::RefLeaseFailed => e
    failure("Force-push refused: #{e.message}")
  end

  def mark_force_push_pending!
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence
    return failure("Unapprove before replacing the PR branch.") if job.approved? || job.landing?
    return failure("Closed Jobs cannot replace PR branches.") if job.closed?
    return failure("Cannot safely force-push without the observed remote branch SHA.") if remote_sha.blank?

    write_artifacts!(
      "branch_divergence_recovery_pending" => {
        "action" => "force_push",
        "user_id" => user.id,
        "at" => Time.current.iso8601
      },
      "branch_divergence_recovery_error" => nil
    )
    log!("branch divergence recovery: force_push queued")
    Result.new(error: nil)
  end

  def record_failure!(message:)
    write_artifacts!(
      "branch_divergence_recovery_pending" => nil,
      "branch_divergence_recovery_error" => {
        "message" => message,
        "user_id" => user.id,
        "at" => Time.current.iso8601
      }
    )
    log!("branch divergence recovery failed: #{message}")
    Result.new(error: nil)
  end

  def discard!
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence

    record_recovery!("discarded")
    restore_job_to_implemented_if_possible!
    Result.new(error: nil)
  end

  def discard_superseded!
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence
    return failure("Current PR head no longer matches the recorded remote SHA.") unless current_pr_head_matches_recorded_remote?

    record_recovery!("superseded_by_current_pr_branch")
    restore_job_to_implemented_if_possible!
    Result.new(error: nil)
  end

  def retry_from_current_pr_branch!(cancel_stale_retry_workflows: true)
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence

    record_recovery!("superseded_by_current_pr_branch", {}, cancel_stale_retry_workflows)
    restore_job_to_implemented_if_possible!
    Result.new(error: nil)
  end

  def adopt_current_pr_head!
    return failure(already_recovered_message) if already_recovered?
    return failure("No branch divergence was recorded for this workflow.") unless divergence
    return failure("Current PR head SHA is unavailable.") if current_pr_head_sha.blank?

    record_recovery!("adopted_current_pr_head", "current_pr_head_sha" => current_pr_head_sha)
    restore_job_to_implemented_if_possible!
    Result.new(error: nil)
  end

  private

  attr_reader :workflow, :job, :user

  def divergence
    @divergence ||= workflow.artifact("branch_divergence").presence
  end

  def branch
    divergence["branch"].presence || job.branch_name
  end

  def remote_sha
    divergence["remote_sha"].presence
  end

  def current_pr_head_matches_recorded_remote?
    current_pr_head_sha.present? && current_pr_head_sha == remote_sha
  end

  # A durable idempotency check shared by every mutating entry point above:
  # once any recovery action (force-push, discard, adopt) has resolved this
  # divergence, a repeated call -- a stale reconciler pass, a duplicate
  # operator confirmation, a retried pending action -- must not replay the
  # git/GitHub side effect or overwrite the recorded outcome.
  def already_recovered?
    workflow.artifact("branch_divergence_recovery").present?
  end

  def already_recovered_message
    action = workflow.artifact("branch_divergence_recovery")["action"]
    "Branch divergence was already resolved (#{action}); no further recovery action is needed."
  end

  def current_pr_head_sha
    return job[:head_sha].presence if job.has_attribute?(:head_sha) && job[:head_sha].present?

    job.mergeability_head_sha.presence || job.pr_checks_sha.presence
  end

  def push_from_workspace!
    GithubAuthenticatedGit.run(repository: job.repository, user: job.user, git: git, operation_type: "git_branch_divergence_force_push") do |url|
      git.run(
        "push",
        "--force-with-lease=refs/heads/#{branch}:#{remote_sha}",
        url,
        "#{@reviewed_sha || "HEAD"}:refs/heads/#{branch}",
        chdir: workspace_path.to_s
      )
    end
  end

  def push_from_checkpoint!(checkpoint)
    GithubClient.for(repository: job.repository, user: job.user)
      .update_branch_ref(
        job.repository.slug, branch, checkpoint.commit_sha,
        expected_sha: remote_sha, source_ref: checkpoint.remote_ref
      )
  end

  # Only a checkpoint that is published (its ref is really on the remote) and
  # that holds exactly the commit this divergence recorded as the workflow's
  # output. Anything else would publish a different tree than the one the
  # operator was shown.
  def publishable_checkpoint
    return @publishable_checkpoint if defined?(@publishable_checkpoint)

    local = divergence["local_sha"].presence
    @publishable_checkpoint =
      if local.blank?
        nil
      else
        RunCheckpoint.published.find_by(workflow_id: workflow.id, commit_sha: local)
      end
  end

  def workspace_path
    WorkflowWorkspace.path_for(workflow)
  end

  def git
    @git ||= GitRunner.new
  end

  def record_recovery!(action, extra = {}, cancel_stale_retry_workflows = true)
    payload = {
      "action" => action,
      "at" => Time.current.iso8601
    }.merge(extra)
    payload["user_id"] = user.id if user

    write_artifacts!(
      "branch_divergence_recovery" => payload,
      "branch_divergence_recovery_pending" => nil,
      "branch_divergence_recovery_error" => nil
    )
    log!("branch divergence recovery: #{action}")
    cancel_stale_retry_workflow_attempts!(action) if cancel_stale_retry_workflows
  end

  # This divergence just got resolved through one recovery path (force-push,
  # discard, or adopt) -- any retry_workflow the reconciler already scheduled
  # to resolve the SAME divergence via a fresh workflow is now redundant and
  # would only race against the branch this just settled. Cancel it rather
  # than let it fire later against a branch that has already moved on.
  # Exempt from the retry budget: the Job did nothing wrong here, recovery
  # simply reached the finish line first.
  def cancel_stale_retry_workflow_attempts!(action)
    reason = "branch divergence recovered via #{action}"

    AutoRetryAttempt.where(job: job, failure_classification: "branch_diverged").retry_workflow.pending.find_each do |attempt|
      attempt.skip_stale_pending!(reason, disposition: AutoRetryAttempt::WAIT_DISPOSITION, reason_code: "branch_divergence_recovered")
    end

    WorkUnits::WorkflowCancellation.cancel_queued_retry_workflows_for_job!(job: job, reason: "branch_divergence_recovered")
  end

  def write_artifacts!(changes)
    next_artifacts = (workflow.artifacts || {}).dup
    changes.each do |key, value|
      if value.nil?
        next_artifacts.delete(key.to_s)
      else
        next_artifacts[key.to_s] = value
      end
    end
    workflow.update!(artifacts: next_artifacts)
  end

  def log!(message)
    latest_run = workflow.latest_run
    JobLog.append!(run: latest_run, chunk: message, kind: "system") if latest_run
  end

  def restore_job_to_implemented_if_possible!
    return unless job.failed? && job.pr_number.present?

    StateTransition.with_source("operator", user: user, reason_key: "branch_divergence_recovery") do
      job.retry_after_failure! if job.may_retry_after_failure?
      job.mark_implemented! if job.may_mark_implemented?
      job.save!
    end
  end

  def failure(message)
    Result.new(error: message)
  end

  def workspace_unavailable_message
    if workflow.cleaned_up_at.present?
      "Workflow workspace was already cleaned up - retry from the current PR branch instead."
    else
      "Workflow workspace is not available on this worker - retry from the current PR branch instead."
    end
  end
end
