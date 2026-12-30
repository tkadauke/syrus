module Steps
  module AutoMergeControl
    extend Base::RecoveryDeclarations
    recovery_family

    # Landing keeps the Job's approval and waits for the PR head/base to change
    # (LandingFailureCode::REBASE_CAP_REACHED); nothing retries automatically.
    recovers :rebase_cap_reached, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none

    MERGE_BASE_MOVED_MESSAGE = "base branch moved after landing validation".freeze
    # Step detail naming the final clean rebase a merge step ran because the
    # base moved after validation, and whether the grade was carried onto it.
    # The work-engine simulator's graded-landing invariant reads it.
    BASE_MOVE_REBASE_DETAIL = "landing_base_moved_rebase".freeze

    # The clean rebase onto a moved base produced a tree no grader has seen.
    # Workflows::AutoMerge's Try branch matches this code and runs the landing
    # grade loop on the rebased head before a fresh merge step.
    class BaseMovedRegrade < Steps::Base::StepFailed
      FAILURE_CODE = "landing_base_moved_regrade".freeze
      problem_code :landing_base_moved_regrade
    end

    # The decision half of the final clean rebase, separated from the GitHub
    # and git calls around it so the work-engine simulator drives the same
    # code. A landing grade is evidence about one merged tree: its head on its
    # base. Carry it onto the rebased head only when LandingValidationCache's
    # base rule holds -- the base commit the grade saw is the one the rebase
    # landed on, or its tree is identical. Any other base move can break the
    # candidate without a conflict, so a decline re-grades. Records the
    # carried validation when it holds; returns the cache decision either way.
    def carry_forward_current_landing_validation_after_base_move!(post_sha:, base_sha:, base_ref:, base_tree_sha: nil)
      validation = workflow.artifact(LandingValidationCache::ARTIFACT_KEY)
      unless validation.is_a?(Hash) && validation["required_graders_passed"] == true
        return LandingValidationCache::Decision.new(false, "this landing recorded no passing validation", "miss", nil, nil)
      end
      if post_sha.blank? || base_sha.blank?
        return LandingValidationCache::Decision.new(false, "the rebased head or its base is unknown", "miss", nil, nil)
      end

      source = LandingValidationCache.carry_forward_source_for(
        job: job,
        base_ref: base_ref,
        base_sha: base_sha,
        base_tree_sha: base_tree_sha,
        grader_fingerprint: validation["grader_fingerprint"],
        changed_files_fingerprint: validation["changed_files_fingerprint"],
        # Only reached when the repository trusts clean rebases: the rebase
        # was clean, so the grade carries onto the moved base.
        allow_base_move: true
      )
      return source unless source.reusable?

      tree_sha = commit_tree_sha_for_current_landing_validation(post_sha)
      LandingValidationCache.record!(
        workflow: workflow,
        head_sha: post_sha,
        tree_sha: tree_sha,
        base_sha: base_sha,
        base_tree_sha: base_tree_sha,
        base_ref: base_ref,
        grader_fingerprint: validation["grader_fingerprint"],
        changed_files_fingerprint: validation["changed_files_fingerprint"],
        validation_source: "final_clean_rebase"
      )
      LandingValidationManifest.carry_forward_from!(
        workflow: workflow, source_workflow: source.workflow || workflow, head_sha: post_sha,
        tree_sha: tree_sha, base_sha: base_sha, base_ref: base_ref
      )
      source
    rescue StandardError => e
      log("#{step.kind}: could not carry landing validation across final clean rebase: #{e.class}: #{e.message}", kind: "system")
      LandingValidationCache::Decision.new(false, "carry-forward failed: #{e.class}", "miss", nil, nil)
    end

    # Whether this merge step's own Try node declares the re-grade branch.
    # A plain merge step (the last one a bounded branch inserted, or one from
    # a Workflow persisted before the branch existed) has none.
    def landing_regrade_branch_available?
      try_id = step.details.to_h["try_id"].presence
      return false unless try_id

      node = find_chain_template_try(workflow.chain_template, try_id)
      Array(node&.dig("on_failure", BaseMovedRegrade::FAILURE_CODE)).any?
    end

    private

    def find_chain_template_try(nodes, try_id)
      case nodes
      when Array
        nodes.each do |node|
          found = find_chain_template_try(node, try_id)
          return found if found
        end
        nil
      when Hash
        return nodes if nodes["type"] == "try" && nodes["id"] == try_id

        nodes.each_value do |value|
          next unless value.is_a?(Array) || value.is_a?(Hash)

          found = find_chain_template_try(value, try_id)
          return found if found
        end
        nil
      end
    end

    def persist_github_mergeability(pr)
      return unless pr

      MergeabilityRecorder.record_github!(job: job, pr: pr)
    end

    # The Run's and Step's own cancels would cascade to the Workflow with no
    # cause, and the attributed cancel below would then find the Workflow
    # already cancelled and record nothing: every deferred landing read as an
    # unattributed cancellation. Cancel them without their cascades so this
    # deferral is the recorded cause.
    def cancel_workflow!
      run.cancel_without_step_cascade!
      Step.suppress_cancel_cascade do
        step.cancel! if step.may_cancel?
        step.save!
      end
      WorkUnits::WorkflowCancellation.cancel!(
        workflow,
        reason: "landing_deferred",
        artifacts: {
          "cancelled_reason" => "landing_deferred",
          "cancelled_at" => Time.current.iso8601
        },
        cause: { initiator_class: "Step", initiator_id: step.id, control_path: "#{step.kind}#defer_landing" }
      )
    end

    def defer_landing_if_possible!
      return unless job.may_defer_landing?

      job.defer_landing!
      job.save! if job.changed?
    end

    def defer_landing_for_retry!(context:, reason:)
      log("#{context}: deferred - #{reason}", kind: "system")
      defer_landing_if_possible!
      LandingQueueProcessorJob.set(wait: LandingQueueProcessor::MERGEABILITY_RECHECK_DELAY).perform_later
      cancel_workflow!
    end

    # Why GitHub refused a merge, decided from the PR's structured state
    # rather than the refusal's message (a 405/409/422 body carries only free
    # text). Re-fetches the PR uncached and compares it with the head SHA the
    # merge was sent with:
    #   :unverifiable -- the PR could not be read; nothing proves the refusal final
    #   :closed       -- the PR is no longer open
    #   :head_moved   -- head.sha is no longer the validated head (a race)
    #   :computing    -- GitHub is still computing mergeability (mergeable_state "unknown")
    #   :needs_rebase -- rebaseable is false, so the rebase merge cannot apply
    #   :refused      -- a final refusal (branch protection, checks, reviews)
    # The merge base is checked by defer_if_base_moved_since_validation!.
    def merge_refusal_verdict(client, pr_number, expected_sha)
      pr = begin
        client.pull_request(repository.slug, pr_number, bypass_cache: true)
      rescue StandardError => e
        log("#{step.kind}: could not re-read PR ##{pr_number} after merge refusal: #{e.class}: #{e.message}", kind: "system")
        nil
      end
      return [ :unverifiable, nil ] unless pr

      persist_github_mergeability(pr)
      verdict =
        if pr.state.to_s != "open" || pr.try(:merged) == true then :closed
        elsif expected_sha.present? && pr.head&.sha.present? && pr.head.sha != expected_sha then :head_moved
        elsif pr.try(:mergeable_state).to_s == "unknown" then :computing
        elsif pr.try(:rebaseable) == false then :needs_rebase
        else :refused
        end
      [ verdict, pr ]
    end

    def retryable_merge_refusal?(verdict)
      %i[unverifiable closed head_moved computing].include?(verdict)
    end

    def defer_if_base_moved_since_validation!(client, pr, context:, branch_name: nil)
      validated_base_sha = job.mergeability_base_sha.to_s.presence
      base_ref = MergeabilityRecorder.base_ref(pr).presence || job.mergeability_base_ref.presence || repository.default_branch
      # No recorded validated base means nothing proves which base the graders
      # ran on: defer so the next preflight records it (NY10: A).
      return defer_unverified_base!(context: context, validated_base_sha: nil, base_ref: base_ref) if validated_base_sha.blank? || base_ref.blank?

      # A base that cannot be read is not a base that stayed put: merging
      # would let GitHub land the head onto whatever the base now is, which no
      # grader ran on. Defer and re-check instead (formal/SyrusModel/LandingBase.lean).
      current_base_sha =
        begin
          client.branch_head_sha(repository.slug, base_ref).to_s.presence
        rescue StandardError => e
          log("#{context}: could not verify base SHA before merge: #{e.class}: #{e.message}", kind: "system")
          nil
        end
      return defer_unverified_base!(context: context, validated_base_sha: validated_base_sha, base_ref: base_ref) if current_base_sha.blank?
      return false if current_base_sha == validated_base_sha

      workflow.set_artifact!(
        "landing_base_moved",
        {
          "validated_base_sha" => validated_base_sha,
          "current_base_sha" => current_base_sha,
          "base_ref" => base_ref,
          "reason" => "base_moved_after_validation",
          "detected_at" => Time.current.iso8601
        }
      )

      rebase_outcome = rebase_and_continue_after_base_move!(client, pr, context: context, base_ref: base_ref, current_base_sha: current_base_sha, branch_name: branch_name)
      return false if rebase_outcome == :continue
      return true if rebase_outcome == :deferred

      defer_landing_for_retry!(
        context: context,
        reason: "#{MERGE_BASE_MOVED_MESSAGE} (#{base_ref} #{validated_base_sha.first(12)} -> #{current_base_sha.first(12)})"
      )
      true
    end

    def defer_unverified_base!(context:, validated_base_sha:, base_ref:)
      workflow.set_artifact!(
        "landing_base_moved",
        {
          "validated_base_sha" => validated_base_sha,
          "current_base_sha" => nil,
          "base_ref" => base_ref,
          "reason" => validated_base_sha ? "base_unverified_before_merge" : "validated_base_not_recorded",
          "detected_at" => Time.current.iso8601
        }
      )
      reason = if validated_base_sha
        "could not read #{base_ref} to confirm it is still #{validated_base_sha.first(12)}; re-checking before merging"
      else
        "no validated base was recorded for this landing; re-checking before merging"
      end
      defer_landing_for_retry!(context: context, reason: reason)
      true
    end

    def handle_needs_rebase!(gate, defer_reason: "mergeable_state=#{deferred_mergeable_state(gate)}", client:)
      if RebaseLoopGuard.noop_rebase_for?(job: job, pr: gate.pr, client: client)
        log("auto_merge: deferred - #{defer_reason}; latest rebase was a no-op for this PR head/base, waiting for GitHub mergeability to refresh", kind: "system")
        defer_landing_if_possible!
        cancel_workflow!
        return
      end

      if rebase_attempt_cap_reached?(gate.pr)
        log("auto_merge: needs_rebase but #{PollRebaseJob::REBASE_ATTEMPT_CAP} consecutive rebase attempts have failed; failing landing", kind: "system")
        fail_with!(:rebase_cap_reached, "auto_merge: #{gate.reason} and rebase cap reached")
      end

      log("auto_merge: deferred - #{defer_reason}; dispatching rebase workflow inline", kind: "system")
      defer_landing_if_possible!

      unless rebase_workflow_active?
        rebase_workflow = RebaseWorkflowSelector.instantiate(job: job, pr: gate.pr)
        log("auto_merge: dispatched rebase #{rebase_workflow.slug}", kind: "system")
        WorkUnits::Launcher.start!(rebase_workflow)
      end

      cancel_workflow!
    end

    def rebase_workflow_active?
      RebaseWorkflowSelector.active_for_stack?(job) || RebaseWorkflowSelector.active_merge_train_for_stack?(job)
    end

    def rebase_attempt_cap_reached?(pr)
      RebaseAttemptGuard.cap_reached?(job, pr: pr)
    end

    def deferred_mergeable_state(gate)
      MergeabilityRecorder.github_state(gate.pr) || "nil"
    end

    def rebase_and_continue_after_base_move!(client, pr, context:, base_ref:, current_base_sha:, branch_name:)
      unless repository.trust_clean_rebase_grade?
        log("#{context}: base moved after validation; #{repository.slug} does not trust clean rebases, deferring for revalidation", kind: "system")
        return nil
      end

      branch = branch_name.presence || job.branch_name.presence || pr&.head&.ref.to_s.presence
      unless branch
        log("#{context}: base moved after validation but no rebased branch is available; deferring for revalidation", kind: "system")
        return nil
      end

      result = ::AutoRebase.new(job, base_branch: base_ref, branch_name: branch).call
      workflow.set_artifact!("landing_base_moved_rebase", result.to_h)

      unless result.succeeded?
        rebase_gate = AutoMergeGate::Result.new(
          outcome: :needs_rebase,
          approved: true,
          reason: "#{context} base moved after landing validation and clean rebase failed: #{result}",
          pr: pr
        )
        handle_needs_rebase!(
          rebase_gate,
          defer_reason: "#{rebase_gate.reason}; rebase_result=#{result.reason}",
          client: client
        )
        return :deferred
      end

      # Nothing left ahead of the base: AutoRebase pushed nothing, so the PR
      # head is not the rebased head. Re-check from a fresh landing instead.
      if result.reason == ::AutoRebase::ALREADY_LANDED_REASON
        log("#{context}: base moved after validation and the branch has nothing left ahead of #{base_ref}; deferring for revalidation", kind: "system")
        return nil
      end

      post_sha = result.post_sha.presence || MergeabilityRecorder.head_sha(pr)
      base_sha = result.base_sha.presence || current_base_sha
      validated_base_sha = job.mergeability_base_sha.to_s.presence
      MergeabilityRecorder.record_local!(
        job: job,
        result: LocalMergeabilityCheck::Result.new(
          state: "clean",
          mergeable: true,
          message: result.note.presence || "final clean rebase passed",
          head_sha: post_sha,
          base_sha: base_sha,
          base_ref: base_ref
        )
      )
      job.update!(
        mergeability_head_sha: post_sha,
        mergeability_base_sha: base_sha,
        mergeability_base_ref: base_ref,
        mergeability_checked_at: Time.current
      )
      workflow.set_artifact!("external_pr_head_sha", post_sha) if context == "external_pr_merge" && post_sha.present?

      base_tree_sha = commit_tree_sha_for_current_landing_validation(base_sha)
      decision = carry_forward_current_landing_validation_after_base_move!(
        post_sha: post_sha, base_sha: base_sha, base_ref: base_ref, base_tree_sha: base_tree_sha
      )
      record_base_move_rebase_detail!(
        validated_base_sha: validated_base_sha, base_sha: base_sha, base_tree_sha: base_tree_sha,
        pre_sha: result.pre_sha, post_sha: post_sha, carried: decision.reusable?, reason: decision.reason
      )
      if decision.reusable?
        log("#{context}: base moved after validation; clean rebase #{result.note}, the grade still holds (#{decision.reason}); continuing landing on #{base_ref} #{base_sha.first(12)}", kind: "system")
        return :continue
      end

      log("#{context}: base moved after validation; clean rebase #{result.note}, but the grade does not carry (#{decision.reason}); " \
          "re-grading #{post_sha.to_s.first(12)} on #{base_ref} #{base_sha.first(12)} before merging", kind: "system")
      regrade_after_base_move!(context: context, branch: branch, base_ref: base_ref, post_sha: post_sha)
    end

    def record_base_move_rebase_detail!(validated_base_sha:, base_sha:, base_tree_sha:, pre_sha:, post_sha:, carried:, reason:)
      validation = workflow.artifact(LandingValidationCache::ARTIFACT_KEY)
      validated_base_tree_sha = validation.is_a?(Hash) ? validation["base_tree_sha"].to_s.presence : nil
      step.update!(details: step.details.to_h.merge(
        BASE_MOVE_REBASE_DETAIL => {
          "validated_base_sha" => validated_base_sha,
          "validated_base_tree_sha" => validated_base_tree_sha,
          "base_sha" => base_sha,
          "base_tree_sha" => base_tree_sha,
          "pre_sha" => pre_sha,
          "post_sha" => post_sha,
          "carried" => carried,
          "reason" => reason.to_s.first(300).presence
        }.compact
      ))
    end

    # The grade did not carry: hand the rebased head to the landing grade
    # loop. The rebase ran in a scratch clone and pushed, so the workflow
    # checkout the graders snapshot still holds the pre-rebase head; move it
    # first. The pre-rebase grade must not name the merge head any more, so
    # the next merge step merges the head GitHub then reports.
    #
    # Bounded: Workflows::AutoMerge nests a fixed number of these branches.
    # A merge step with none left (or whose checkout cannot be moved) defers
    # the landing instead, and the next landing attempt grades from the start.
    def regrade_after_base_move!(context:, branch:, base_ref:, post_sha:)
      rebase = workflow.artifact("landing_base_moved_rebase")
      workflow.set_artifact!("landing_base_moved_regrade", rebase.to_h.merge("requested_at" => Time.current.iso8601)) if rebase.is_a?(Hash)
      workflow.delete_artifacts!("landing_base_moved_rebase")

      unless landing_regrade_branch_available?
        log("#{context}: no re-grade branch left for this landing; deferring so the next attempt grades the rebased head", kind: "system")
        return nil
      end
      return nil unless sync_workspace_to_rebased_head!(branch: branch, base_ref: base_ref, post_sha: post_sha, context: context)

      mark_failure_code!(BaseMovedRegrade::FAILURE_CODE)
      raise BaseMovedRegrade,
            "#{context}: base moved after landing validation; re-grading rebased head #{post_sha.to_s.first(12)} before merging"
    end

    def sync_workspace_to_rebased_head!(branch:, base_ref:, post_sha:, context:)
      workspace.setup
      chdir = workspace.path.to_s
      git = GitRunner.new(env: { "GIT_TERMINAL_PROMPT" => "0" })
      refspecs = [ "+refs/heads/#{branch}:refs/remotes/origin/#{branch}" ]
      refspecs << "+refs/heads/#{base_ref}:refs/remotes/origin/#{base_ref}" if workspace.base_ref == "origin/#{base_ref}"
      authenticated_git("git_landing_regrade_fetch", git: git) { |url| git.run("fetch", "--no-tags", url, *refspecs, chdir: chdir) }
      git.run("reset", "--hard", post_sha, chdir: chdir)
      head = git.run("rev-parse", "HEAD", chdir: chdir).strip
      return true if head == post_sha

      log("#{context}: workflow checkout is at #{head.first(12)}, not the rebased head #{post_sha.first(12)}; deferring for revalidation", kind: "system")
      false
    rescue StandardError => e
      log("#{context}: could not move the workflow checkout to the rebased head #{post_sha.to_s.first(12)}: #{e.class}: #{e.message}; deferring for revalidation", kind: "system")
      false
    end

    def commit_tree_sha_for_current_landing_validation(head_sha)
      content = RepositoryContent.for(repository, user: job.user)
      content.tree_sha(content.revision(head_sha)).to_s.presence
    rescue StandardError
      nil
    end
  end
end
