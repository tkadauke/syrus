module Actions
  module Review
    class PullRequest < Subject
      TYPE = "job"
      READ_ONLY = %w[copy_pr_link edit_diff_preferences].freeze
      KEYS = %w[poll_feedback check_mergeability recheck_pr_checks rebase retry_pr_ingestion rerun_graders
        push_commits force_push_branch discard_branch_output override_landing_blocker copy_pr_link edit_diff_preferences].freeze

      def self.job_for(record) = record
      def self.scope(jobs) = jobs.includes(:repository)
      def revision = job_revision
      def number = job.pr_number || job.external_pr_number
      def label = [ job.repository.slug, number && "##{number}", job.branch_name ].compact.join(" ")
      def divergence = latest&.artifact("branch_divergence")
      def blocker = job.landing_queue_blocked_reason.to_h.with_indifferent_access[:key]

      def self.picker_scope(jobs, key)
        jobs = scope(jobs)
        jobs = jobs.where.not(state: %w[closed backlog]) unless READ_ONLY.include?(key)
        return jobs.external_pr_kind if key == "retry_pr_ingestion"
        return jobs.where.not(pr_number: nil) if key == "poll_feedback"
        if key.in?(%w[copy_pr_link check_mergeability rebase recheck_pr_checks override_landing_blocker])
          jobs = jobs.with_pr
          jobs = jobs.where(pr_checks_state: %w[pending failing]) if key == "recheck_pr_checks"
          jobs = jobs.where(pr_checks_state: "failing") if key == "override_landing_blocker"
        end
        if key.in?(%w[rerun_graders push_commits force_push_branch discard_branch_output])
          failed = latest_workflows(jobs).where(state: "failed")
          if key == "rerun_graders"
            failed = failed.where(id: WorkflowSourceSnapshot.published.select(:workflow_id))
          elsif key == "push_commits"
            failed = failed.where(cleaned_up_at: nil)
            jobs = jobs.where(branch_deleted_at: nil).where.not(branch_name: [ nil, "" ])
          else
            failed = failed.where(id: WorkflowArtifactValue.where(key: "branch_divergence").select(:workflow_id))
          end
          jobs = jobs.where(id: failed.select(:job_id))
        end
        jobs
      end

      def commands(keys = KEYS)
        return {} unless number || job.external_pr? || latest&.failed? || visual_state? && !active_work?

        rows = { "copy_pr_link" => number.present?, "edit_diff_preferences" => true }
        return rows if (keys - READ_ONLY).empty?
        return rows unless writable? && job.open? && !job.backlog?

        if number
          rows["poll_feedback"] = job.pr_number.present?
          rows["check_mergeability"] = true
          rows["recheck_pr_checks"] = job.pr_checks_state.in?(%w[failing pending]) || blocked(:checks)
          rows["rebase"] = status(repairs.rebase) if keys.include?("rebase")
          if keys.include?("override_landing_blocker") && blocker.in?(%w[pr_checks_failing_inherited pr_checks_failing_base_unknown pr_checks_failing_base_stale])
            rows["override_landing_blocker"] = (job.landing_blocker_override_key.blank? || job.landing_blocker_override_used_at.present?) &&
              job.pr_checks_state == "failing" && job.pr_checks_sha.present? &&
              [ job.mergeability_head_sha, head ].compact_blank.all? { |head| head == job.pr_checks_sha }
          elsif blocker == "approval_not_satisfied"
            rows["override_landing_blocker"] = blocked(:approval)
          end
        end
        if keys.include?("retry_pr_ingestion") && job.external_pr? && job.external_pr_ingest_blocked?
          rows["retry_pr_ingestion"] = !active_work? || blocked(:active)
        end
        return rows unless keys.intersect?(%w[rerun_graders push_commits force_push_branch discard_branch_output]) && latest&.failed?

        rows["rerun_graders"] = status(repairs.rerun_graders) if keys.include?("rerun_graders")
        return rows unless keys.intersect?(%w[push_commits force_push_branch discard_branch_output])

        if divergence && !latest.artifact("branch_divergence_recovery") && !latest.artifact("branch_divergence_recovery_pending")
          rows["discard_branch_output"] = true
          rows["force_push_branch"] = if job.approved? || job.landing?
            blocked(:unapprove)
          else
            divergence["remote_sha"].present?
          end
        elsif keys.include?("push_commits") && !divergence && pending_commits?
          rows["push_commits"] = !active_work? || blocked(:active)
        end
        rows
      end

      def pending_commits?
        return false if latest.cleaned_up_at || latest.artifact("commits_pushed_at") || job.branch_name.blank? || job.branch_deleted_at
        return false if latest.workspace_lifecycle_state == "storage_lost"

        mutation = WorkflowWorkspaceRecovery.latest_mutation_head(latest)
        return true if mutation.present? && mutation != (job.mergeability_head_sha || job.pr_checks_sha)

        path = WorkflowWorkspace.path_for(latest)
        return false unless path.join(".git").exist?

        GitRunner.new.run("--no-optional-locks", "status", "--porcelain", chdir: path.to_s, timeout: 1).present?
      rescue GitRunner::GitError, Errno::ENOENT
        false
      end

      def details(key = nil)
        batch = repairs.grader_rerun if key == "rerun_graders"
        super.merge(
          workflow_id: latest&.id,
          branch: divergence&.dig("branch") || job.branch_name,
          remote: divergence&.dig("remote_sha"),
          checks: job.pr_checks_failing_names,
          blocker_key: blocker,
          pr_url: number && "https://github.com/#{job.repository.slug}/pull/#{number}",
          graders: batch&.shards&.map { |step| step.details["target_label"] || step.details["name"] || step.id },
          batch: batch && Digest::SHA256.hexdigest(JSON.generate(batch.identity)),
          head: batch&.snapshot&.source_sha || job.pr_checks_sha || job.mergeability_head_sha || job.head_sha
        )
      end
    end
  end
end
