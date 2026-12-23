module Workflows
  # Approved external PR ready to land.
  #
  #   mergeability_preflight → prepare → grader_fanout → grader_collect → external_pr_merge
  #
  # Same-repository external PRs can be repaired before landing:
  #
  #   mergeability_preflight → prepare → retry_until(grader_fanout → grader_collect, repair: landing_fix) → external_pr_merge
  #
  # Prepare installs dependencies before graders run on the external
  # PR's HEAD to validate before merging. No normal push step —
  # same-repository repair commits
  # are pushed by the final external_pr_merge step, while fork PRs
  # receive a REQUEST_CHANGES review on grader failure and fail_landing!
  # reverts the job to :implemented for contributor follow-up.
  class ExternalPrMerge < Base
    steps :mergeability_preflight,
          :prepare,
          :grader_fanout,
          :grader_collect,
          :external_pr_merge

    def self.trigger_kind = "external_pr_merge"

    def self.queue_name = :merges

    def self.steps_for(job)
      grade_gate = if same_repository_external_pr?(job)
        Workflows::RetryUntil.new(
          max_iterations: AppSetting.grade_max_iterations,
          repair_first: false,
          repair: [ :landing_fix ],
          check: [ :grader_fanout, :grader_collect ]
        )
      else
        [ "grader_fanout", "grader_collect" ]
      end

      [
        "mergeability_preflight",
        "prepare",
        grade_gate,
        "external_pr_merge"
      ].flatten
    end

    def self.after_success(workflow)
      LandingQueueProcessor.try_land!
      DeployContinuousTrigger.after_landing!(workflow.job.repository)
    end

    def self.after_fail(workflow)
      job = workflow.job
      cleanup_unrepaired_workspace(workflow)
      LandingWorkJobState.ensure_landing!(job: job, workflow: workflow, reason: "external_pr_merge_failed") if job && !job.landing?
      return unless job&.landing?

      post_grader_failure_review!(workflow) if grader_failure?(workflow)

      LandingFailureHandler.call(job: job, reason: failure_reason_for(workflow), run: latest_failed_run(workflow))
    end

    # See Workflows::AutoMerge#after_cancel -- without this hook a cancelled
    # external_pr_merge workflow (e.g. "Stop Landing") would leave the Job
    # stuck in :landing.
    def self.after_cancel(workflow)
      job = workflow.job
      cleanup_unrepaired_workspace(workflow)
      return unless job&.landing?

      LandingFailureHandler.call(job: job, reason: "operator stopped landing", code: LandingFailureCode::ATTRIBUTABLE_FAILURE)
    end

    def self.cleanup_unrepaired_workspace(workflow)
      return if workflow.steps.where(kind: "landing_fix", state: "succeeded").exists?

      WorkflowWorkspace.cleanup_for(workflow)
    end

    def self.failure_reason_for(workflow)
      explicit_reason = workflow.failure_reason.presence || workflow.artifact("failure_reason").presence
      return explicit_reason if explicit_reason

      run = latest_failed_run(workflow)
      diagnostic = run&.run_diagnostic
      return "#{diagnostic.error_class}: #{diagnostic.error_message}" if diagnostic

      "external_pr_merge workflow failed"
    end

    def self.latest_failed_run(workflow)
      workflow.runs.where(state: "failed").includes(:run_diagnostic).reorder(created_at: :desc).first
    end

    # The landing failed on graders only when the last grading pass did. A
    # same-repository PR's first pass can fail and its landing_fix repair pass
    # succeed; reporting the repaired pass asked the author to fix checks that
    # were already green (and a bot author never would).
    def self.grader_failure?(workflow)
      Workflows::StepPreloader.sorted(workflow.steps.where(kind: "grader_collect"), descending: true).first&.failed? || false
    end

    def self.same_repository_external_pr?(job)
      client = GithubClient.for(repository: job.repository, user: job.user)
      pr = client.pull_request(job.repository.slug, job.external_pr_number, bypass_cache: true)
      pr.head&.repo&.full_name == job.repository.slug
    rescue StandardError => e
      Rails.logger.warn("[ExternalPrMerge] could not classify external PR ##{job.external_pr_number} for #{job.slug}: #{e.class}: #{e.message}")
      false
    end

    # Posts a REQUEST_CHANGES review on the external PR when required graders
    # fail at landing. Fork PRs can't be auto-fixed by Syrus, so the message
    # asks the contributor to push a fix to their branch. Same-repo PRs get
    # the same notification since the ExternalPrMerge workflow has no repair
    # step; the operator re-approves after the contributor pushes a fix.
    def self.post_grader_failure_review!(workflow)
      job = workflow.job
      client = GithubClient.for(repository: job.repository, user: job.user)
      pr = client.pull_request(job.repository.slug, job.external_pr_number)

      is_fork = pr.head&.repo&.full_name != job.repository.slug

      failed_names = workflow.steps
                             .where(kind: "grader", state: "failed")
                             .filter_map { |s| s.details&.fetch("name", nil) }

      body = build_grader_failure_body(failed_names, is_fork)
      client.create_pr_review(job.repository.slug, job.external_pr_number,
                              event: "REQUEST_CHANGES", body: body)
    rescue StandardError => e
      Rails.logger.warn("[ExternalPrMerge] grader failure review failed for #{job.slug}: #{e.class}: #{e.message}")
    end

    def self.build_grader_failure_body(failed_names, is_fork)
      lines = [ ExternalPrReviewRecovery::SYRUS_GRADER_FAILURE_PREFIXES.last ]
      lines << ""
      failed_names.each { |name| lines << "- **#{name}**" }
      lines << ""
      lines << if is_fork
        "Please fix the failing checks and push a new commit to your branch."
      else
        "Please fix the failing checks and push a new commit to this branch."
      end
      lines.join("\n")
    end
  end
end
