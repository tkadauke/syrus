module Steps
  class StackAutoRebase < Base
    include PublicationStep
    def call
      log("stack_auto_rebase: attempting deterministic stack rebase (#{workflow.slug})")

      reconciliation = StackRebasePlanReconciler.call(workflow)
      if reconciliation.stopped?
        supersede_stale_plan!(reconciliation.evidence, recreate: reconciliation.recreate?)
        raise RunEndedExternally, "stack_auto_rebase: stale plan was superseded before branch mutation"
      end
      if reconciliation.status == "refreshed"
        log("stack_auto_rebase: refreshed stale plan to include live descendants #{reconciliation.evidence['live_job_ids'].join(', ')}")
      end

      results = []
      pending = []
      entries = stack_entries

      entries.each do |entry|
        stack_job = Job.find_by(id: entry.fetch("job_id"))
        unless rebaseable_job?(stack_job)
          results << entry.merge("result" => { "succeeded" => false, "reason" => "not_rebaseable" })
          pending << entry
          break
        end

        result = ::AutoRebase.new(stack_job, base_branch: entry["base_branch"]).call
        results << entry.merge("result" => result.to_h)

        finalize_already_landed!(stack_job, entry, result) if result.reason == ::AutoRebase::ALREADY_LANDED_REASON

        if result.succeeded?
          log("stack_auto_rebase: #{stack_job.slug} clean - #{result.note || result.reason}")
          next
        end

        log("stack_auto_rebase: #{stack_job.slug} #{result.reason} - falling through to stack_agent_rebase")
        pending << entry
        break
      end

      processed_ids = results.map { |entry| entry["job_id"] }
      pending.concat(entries.reject { |entry| processed_ids.include?(entry["job_id"]) })
      workflow.set_artifact!(StackRebasePlan::RESULTS_ARTIFACT, results)
      workflow.set_artifact!(StackRebasePlan::AGENT_PENDING_ARTIFACT, pending)

      skip_agent_rebase! if pending.empty?
    end

    private

    def supersede_stale_plan!(evidence, recreate:)
      log("stack_auto_rebase: rejected stale plan (#{evidence['reason']}); superseding before branch mutation")
      requested_by = workflow.artifact("requested_by").presence || "system"
      agent_provider = workflow.agent_provider
      # Only a recreated plan has a replacement to take over the Job. A
      # deferred one has none; calling it superseded left a Job that this
      # Workflow had lifted to :running stranded there.
      reason = recreate ? Workflow::SUPERSEDED_BY_REBASE_REASON : Workflow::STACK_REBASE_DEFERRED_REASON
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason:,
        cause: {
          kind: "stack_topology_repair",
          initiator_class: "Workflow",
          initiator_id: workflow.id,
          control_path: "stack_auto_rebase#supersede_stale_plan!",
          source: evidence
        },
        artifacts: {
          "cancelled_reason" => reason,
          "stack_rebase_plan_reconciliation" => evidence
        }
      )
      return unless recreate

      replacement = RebaseWorkflowSelector.instantiate(
        job: job.reload,
        agent_provider: agent_provider,
        requested_by: requested_by
      )
      WorkUnits::Launcher.start!(replacement)
    end

    def stack_entries
      Array(workflow.reload.artifact(StackRebasePlan::STACK_ARTIFACT))
    end

    def rebaseable_job?(stack_job)
      stack_job.present? &&
        (stack_job.open? || stack_job.failed?) &&
        stack_job.branch_name.present? &&
        (stack_job.pr_number.present? || stack_job.external_pr_number.present?)
    end

    def finalize_already_landed!(stack_job, entry, result)
      base_branch = entry["base_branch"].presence || stack_job.effective_base_branch

      if stack_job.may_close?
        workflow.request_job_closure!(stack_job, "pr_merged")
        log("stack_auto_rebase: #{stack_job.slug} will close as pr_merged - #{result.note}")
      else
        log("stack_auto_rebase: #{stack_job.slug} is #{stack_job.state} and was left as-is - #{result.note}")
      end

      close_landed_pull_request!(stack_job, base_branch)
    rescue StandardError => e
      log("stack_auto_rebase: could not finalize #{stack_job.slug} as landed: #{e.class}: #{e.message}")
    end

    def close_landed_pull_request!(stack_job, base_branch)
      return if stack_job.pr_number.blank?

      client = GithubClient.for(repository: stack_job.repository, user: stack_job.user)
      client.add_issue_comment(
        stack_job.repository.slug, stack_job.pr_number,
        "Closing: every commit on `#{stack_job.branch_name}` is already on `#{base_branch}`, " \
        "so this PR has nothing left to merge. Syrus recorded #{stack_job.slug} as landed."
      )
      client.close_pull_request(stack_job.repository.slug, stack_job.pr_number)
    end

    def skip_agent_rebase!
      next_step = step.next_step
      return unless next_step&.kind == "stack_agent_rebase"
      return unless next_step.may_skip?

      reason = "stack auto-rebase already succeeded"
      log("[#{step.kind}] skipping downstream step ##{next_step.id} (#{next_step.kind}): #{reason}")
      next_step.skip_with_reason!(reason)
    end
  end
end
