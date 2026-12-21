module Workflows
  # Repair workflow for a broken main branch. Spawned by
  # MainHealthChangedService when main_health transitions to broken.
  #
  # Chain:
  #   prepare → preflight_grader_fanout → <preflight_grader steps> → preflight_grader_collect
  #     → retry_until(implement, grader_fanout, grader_collect)
  #     → summarize → test_plan → pr_open
  #
  # Prepare runs first so that graders have installed dependencies available
  # (bundle install, npm ci, etc.) — many graders require them.
  #
  # The preflight phase runs graders against the current workspace before
  # the agent is invoked. If all required graders pass, the broken signal was
  # a false positive. PreflightGraderCollect cancels the downstream implement
  # chain and after_success marks the repository healthy without the agent running.
  #
  # If graders fail in the preflight phase, the chain continues normally:
  # implement → grade loop → summarize → test_plan → pr_open. The agent
  # implements a fix, opens a PR, and PollPullRequestJob calls
  # MainHealthChangedService.repair_landed! when the PR merges.
  class MainBranchRepair < Base
    def self.trigger_kind = "main_branch_repair"

    def self.steps_for(job)
      MainHealthChangedService.refresh_repair_context!(job)

      syrus_yml = resolve_default_branch_syrus_yml(job)
      prepare_then(
        job,
        "preflight_grader_fanout",
        "preflight_grader_collect",
        grader_retry_loop(job, :implement, syrus_yml: syrus_yml),
        initial_pr_finish_steps(job, syrus_yml: syrus_yml)
      )
    end

    # Called when the workflow finishes successfully.
    #
    # Full-repair path (preflight graders failed → agent fixed the code →
    # PR opened): no action here. The normal job lifecycle handles approval
    # and landing; PollPullRequestJob calls MainHealthChangedService.repair_landed!
    # when the PR merges.
    #
    # Preflight path (graders passed → no fix needed): the preflight graders
    # now run the :ci phase plan (see Steps::PreflightGraderFanout), the same
    # set of graders that mark ci_health broken, so a preflight pass is
    # conclusive evidence for both signals — update grader_health AND
    # ci_health to healthy, notify MainHealthChangedService of the transition
    # so landing can resume, and close the anchor job.
    def self.after_success(workflow)
      return mark_inconclusive!(workflow) if workflow.class.find(workflow.id).artifact("preflight_inconclusive").present?

      # Read through the artifact abstraction so this remains correct now that
      # workflow artifacts live in the side table rather than the JSON column.
      preflight_sha = workflow.class.find(workflow.id).artifact("preflight_passed").to_s.presence
      return unless preflight_sha

      repository = workflow.job.repository.reload
      previous_health = repository.main_health
      was_landing_paused = repository.landing_paused?
      sha = repository.last_health_checked_sha.to_s.presence
      return mark_inconclusive!(workflow) unless sha == preflight_sha

      updates = { grader_health: "healthy", ci_health: "healthy" }
      updates[:last_graded_sha] = sha if sha
      updates[:last_ci_evaluated_sha] = sha if sha
      repository.update!(updates)
      MainBranchHealth::HealthCheck.record_grader_workflow(
        repository: repository,
        workflow: workflow,
        sha: sha || "unknown",
        grader_health: "healthy",
        grader_failed_names: []
      )
      repository.reload

      # Close the anchor first: the health-change handler supersedes every
      # repair still in preflight, which would otherwise claim this one.
      close_anchor_job!(workflow)

      if repository.main_health != previous_health || (was_landing_paused && repository.main_health == "healthy")
        MainHealthChangedService.on_health_change!(repository)
      end
    end

    # Preflight could not prove main broken or healthy (infrastructure retries
    # exhausted, missing/cancelled results). Never spawn a coding repair from
    # missing evidence: keep main health inconclusive, tell the operator, and
    # close the anchor job.
    private_class_method def self.mark_inconclusive!(workflow)
      repository = workflow.job.repository.reload
      sha = repository.last_health_checked_sha.to_s.presence
      names = Array(workflow.class.find(workflow.id).artifact("preflight_inconclusive")).filter_map { |entry| entry["name"] }

      repository.update!(grader_health: "inconclusive", ci_health: "inconclusive")
      MainBranchHealth::HealthCheck.record_grader_workflow(
        repository: repository, workflow: workflow, sha: sha || "unknown",
        grader_health: "inconclusive", grader_failed_names: names
      )
      MainHealthChangedService.on_health_change!(repository.reload)
      close_anchor_job!(workflow, reason: "preflight_inconclusive")
    end

    private_class_method def self.close_anchor_job!(workflow, reason: "preflight_passed")
      StateTransition.with_source("system") do
        job = workflow.job.reload
        job.close_with_reason!(reason) if job.may_close?
      end
    end
  end
end
