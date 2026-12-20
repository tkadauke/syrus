module Steps
  # Iteration-decision Step. Runs after all per-grader Steps in the
  # loop iteration have completed (succeeded OR failed — graders
  # don't short-circuit each other; they all run regardless). If any
  # *required* grader Step in this iteration ended in `:failed`,
  # this Step raises StepFailed, which the dispatcher recognizes as
  # the loop's iteration signal (see StepDispatcher#fail! handling
  # for grader_collect kind). Otherwise it succeeds and the chain
  # advances past the loop.
  #
  # Aggregating the iteration's results into a single artifact is a
  # convenience for Prompts::GradeFailureFeedback (Phase C) — the
  # prompt can iterate this rollup instead of walking the chain
  # manually. The Step#details on each grader Step remains the
  # source of truth.
  class GraderCollect < Base
    include GradeLoopMember

    recovers :grader_timeout_repeated, with: :repair_with, automatic: false, session: :fresh,
             target: :loop_start, guidance: :required

    def self.recovery_loop_role = :collector
    # Set on this Step's `details` when every failing required grader this
    # iteration was classified transient/infrastructure (worker_died, a full
    # disk, a DB lock timeout, ...) rather than a code defect --
    # StepDispatcher reads this to skip materializing a repair agent step
    # (e.g. landing_fix) for the next iteration: there is nothing for an
    # agent to fix, only a regrade to retry. See the note on
    # infrastructure_failed_required below.
    TRANSIENT_ONLY_FAILURE_DETAIL_KEY = "transient_only_required_grader_failure"

    # A required grader that failed with one of these never reached a verdict
    # on the tree: the worker died, the disk filled, the database would not
    # answer. GraderLoopProgress reads this too -- a grader with no verdict
    # cannot be evidence that a repair stopped making progress.
    INFRASTRUCTURE_FAILURE_CLASSIFICATIONS = %w[
      source_snapshot_metadata_invalid
      workspace_clone_timeout
      workspace_checkout_invalid
      database_capacity
      database_lock
      schema_version_skew
      run_job_crashed
      disk_full
      git_transport_transient
      prepare_network_transient
      worker_environment_missing
      grader_cancelled
      silent_timed_out
      timed_out
      timeout
      worker_died
      worker_died_under_resource_pressure
    ].freeze

    def call
      grader_steps = current_iteration_graders
      carried_forward = carried_forward_grader_entries
      carried_forward.concat(resolved_deduplicated_grader_entries(grader_steps))
      target_health_skipped = target_health_skipped_entries
      reject_unexplained_empty_iteration!(grader_steps, carried_forward, target_health_skipped)
      @manifest_grader_steps = grader_steps
      @manifest_carried_forward = carried_forward
      @manifest_target_health_skipped = target_health_skipped
      # Decided before the iteration is recorded, so the round's results and
      # the repair prompt already say which timeouts stopped being transient.
      repeated_timeouts = escalate_repeated_timeouts!(grader_steps)
      append_iteration_results!(grader_steps, carried_forward, target_health_skipped)
      archive_grade_logs!(grader_steps)

      # Carried-forward graders (rerun_only_failed) never appear here — they
      # are, by construction, graders that already passed and so were never
      # candidates for `failed_required` in the first place. Nothing else to
      # merge in for the pass/fail decision.
      failed_required = grader_steps.select do |g|
        g.details && g.details["required"] && g.state == "failed"
      end
      cancelled_required = grader_steps.select do |g|
        g.details && g.details["required"] && g.state == "cancelled"
      end
      record_grader_loop_metrics!(grader_steps, failed_required: failed_required)

      unsuccessful_required = failed_required + cancelled_required
      inconclusive_required = unsuccessful_required.select { |g| infrastructure_failed_step?(g) }
      # A timeout that repeated on the same tree and selection is a measured
      # failure (GraderTimeoutEscalation): it gets a repair, not another
      # unchanged regrade. It is still no verdict on the tests, so it never
      # caches a conclusion and is never offered to rung-0 dismissal.
      repeated_timeouts &= inconclusive_required
      infrastructure_failed_required = inconclusive_required - repeated_timeouts
      real_failed_required = unsuccessful_required - inconclusive_required
      # An override is one-shot evidence for a gate that can otherwise
      # advance. Do not consume it while an unrelated infrastructure failure
      # still forces the whole gate to retry, or a repeated timeout fails it.
      gate_can_advance = infrastructure_failed_required.empty? && repeated_timeouts.empty?
      overridden_required = gate_can_advance ? apply_outcome_overrides!(real_failed_required, grader_steps) : []
      real_failed_required -= overridden_required
      infrastructure_evidence = if inconclusive_required.any?
        record_infrastructure_evidence!(inconclusive_required)
      end
      if inconclusive_required.any?
        log("[grader_collect] grader conclusion not cached — required grader infrastructure failure")
      else
        aggregate_status = GraderConclusionCache.aggregate_status_for(unsuccessful_required)
        record_grader_conclusions!(grader_steps, aggregate_status, carried_forward)
      end

      grader_fingerprint = workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY)
      if inconclusive_required.any?
        # Already logged above with the reason.
      elsif current_head_sha.present? && (grader_steps.any? || carried_forward.any?)
        log("[grader_collect] grader conclusion cached for #{current_head_sha.first(7)} (fingerprint: #{grader_fingerprint&.first(8)})")
      elsif target_health_skipped.any?
        log("[grader_collect] grader conclusion not cached — all results came from target health records")
      else
        log("[grader_collect] grader conclusion NOT cached — sha=#{current_head_sha.inspect} steps=#{grader_steps.size}")
      end

      if unsuccessful_required.empty?
        skipped_count = target_health_skipped.size
        log("[grader_collect] all required graders passed (#{grader_steps.size} grader Step(s) ran, #{skipped_count} target-health skip(s))")
        record_landing_validation!
        return
      end

      if ci_repair_target_fixed?(grader_steps, carried_forward, target_health_skipped)
        record_ci_repair_advisories!(unsuccessful_required)
        return
      end

      if real_failed_required.empty? && repeated_timeouts.empty?
        if overridden_required.any? && infrastructure_failed_required.empty?
          log("[grader_collect] exact-evidence outcome override accepted: #{grader_names(overridden_required).join(', ')}")
          record_validation_manifest!(head_sha: current_head_sha, base_sha: landing_base_sha, base_ref: landing_base_ref)
          return
        end
        fail_for_infrastructure!(infrastructure_failed_required, evidence: infrastructure_evidence)
      end

      fail_for_repeated_timeouts!(repeated_timeouts) if real_failed_required.empty?

      if dismissed_by_rung_zero?(real_failed_required)
        fail_for_repeated_timeouts!(repeated_timeouts) if repeated_timeouts.any?
        fail_for_infrastructure!(infrastructure_failed_required, evidence: infrastructure_evidence) if infrastructure_failed_required.any?
        # A dismissed failure passes this collect, so it must leave the same
        # SHA-bound landing evidence a clean pass does. Without it the landing
        # gate finds only an older manifest, refuses the branch as "moved after
        # grading", and ejects a train whose graders were in fact accepted.
        record_landing_validation!
        return
      end

      # A repeated timeout beside a real failure is measured too, so it is
      # named with it; the repair sees both.
      failed_names = grader_names(real_failed_required + repeated_timeouts).join(", ")
      log("[grader_collect] required graders failed: #{failed_names}")
      # The same Problem rung 0 just adjudicated, carried on the failure rather
      # than re-derived from this message downstream.
      fail_with!(:grader_failure, "required graders failed: #{failed_names}",
                 evidence: { grader_names: grader_names(real_failed_required + repeated_timeouts) })
    end

    private

    def apply_outcome_overrides!(failed_required, all_graders)
      required_plan = all_graders.select { |grader| grader.details.to_h["required"] }.map do |grader|
        details = grader.details.to_h
        {
          "grader_key" => details["target_label"].presence || details["name"],
          "command_fingerprint" => details.dig("target_fingerprints", "command_fingerprint"),
          "required" => true
        }
      end.sort_by { |entry| entry["grader_key"].to_s }

      candidates = failed_required.to_h do |grader|
        [ grader, WorkflowOutcomeOverrides::GraderResult.new(
          workflow: workflow, grader_step: grader,
          candidate_head_sha: current_head_sha, candidate_tree_sha: current_tree_sha,
          candidate_base_sha: landing_base_sha,
          grader_plan_digest: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY),
          required_grader_plan: required_plan
        ) ]
      end
      return [] unless candidates.values.all?(&:applicable?)

      candidates.filter_map { |grader, candidate| grader if candidate.apply! }
    end

    def ci_repair_target_fixed?(grader_steps, carried_forward, target_health_skipped)
      return false unless workflow.trigger_kind == "ci_failure"
      return false unless commits_ahead_of_original_ci_head?
      # Covering the check that opened the repair is necessary, but it cannot
      # turn another required grader's failure into advisory evidence. A
      # successful collect is evidence for the whole required plan.
      return false if grader_steps.any? { |grader| grader.details.to_h["required"] && !grader.succeeded? }

      results = grader_steps.map do |grader|
        details = grader.details.to_h
        { "name" => details["name"], "target_label" => details["target_label"], "ci_checks" => details["ci_checks"], "passed" => grader.succeeded? }
      end
      results.concat(carried_forward.map { |entry| entry.slice("name", "target_label", "ci_checks").merge("passed" => true) })
      results.concat(target_health_skipped.map { |entry| entry.slice("name", "target_label", "ci_checks").merge("passed" => true) })

      checks = Array(workflow.artifact("failed_checks"))
      return false if checks.empty?

      mappings = checks.map do |check|
        check = check.to_h.stringify_keys
        covering = results.select { |result| grader_covers_check?(result, check) }
        { "check_name" => check["name"], "grader_names" => covering.map { |result| result["name"] }, "passed" => covering.any? && covering.all? { |result| result["passed"] } }
      end
      return false unless mappings.all? { |mapping| mapping["passed"] }

      workflow.set_artifact!("ci_repair_covered_checks", {
        "original_head_sha" => workflow.artifact("head_sha"),
        "repaired_head_sha" => current_head_sha,
        "mappings" => mappings,
        "recorded_at" => Time.current.iso8601
      })
      log("[grader_collect] graders covering the originally failing CI checks passed; allowing the committed repair to proceed")
      true
    end

    def grader_covers_check?(result, check)
      check_name = check["name"].to_s
      return true if Array(result["ci_checks"]).map(&:to_s).include?(check_name)

      target_label = check.dig("target_context", "target_label").to_s
      return true if target_label.present? && result["target_label"].to_s == target_label

      normalized_check_name(check_name) == normalized_check_name(result["name"])
    end

    def normalized_check_name(name)
      name.to_s.downcase.gsub(/[^a-z0-9]+/, "-").sub(/-ci\z/, "").sub(/\Aci-/, "").delete_suffix("-")
    end

    def commits_ahead_of_original_ci_head?
      original_head_sha = workflow.artifact("head_sha").to_s
      repaired_head_sha = current_head_sha.to_s
      return false if original_head_sha.blank? || repaired_head_sha.blank? || original_head_sha == repaired_head_sha

      GitRunner.new.run("merge-base", "--is-ancestor", original_head_sha, repaired_head_sha, chdir: workspace.path.to_s)
      true
    rescue GitRunner::GitError
      false
    end

    def record_ci_repair_advisories!(failed_graders)
      evidence = failed_graders.map do |grader|
        details = grader.details.to_h
        base_retry = details["base_retry_result"].to_h
        {
          "grader_step_id" => grader.id,
          "name" => details["name"],
          "target_label" => details["target_label"],
          "base_retry" => base_retry.presence,
          "exit_code" => details["exit_code"],
          "output" => details["output"]
        }.compact.merge("failed_on_base" => base_retry["inherited"])
      end
      workflow.set_artifact!("ci_repair_advisory_grader_failures", {
        "graders" => evidence,
        "recorded_at" => Time.current.iso8601
      })
      failed_graders.each do |grader|
        grader.update!(details: grader.details.to_h.merge("advisory_failure" => true))
      end
      log("[grader_collect] advisory required grader failures: #{grader_names(failed_graders).join(', ')}")
    end

    # Writes every non-passing grader's complete log into the workspace and
    # records an index of them on the workflow, so the repair agent that runs
    # next gets a preview plus a path to the whole log instead of an excerpt
    # chosen for it. Only non-passing graders are archived: a grader that
    # passed has nothing for a repair agent to read, and the manifest travels
    # in the artifacts column, which is already over a megabyte on a busy
    # workflow.
    #
    # Best-effort on purpose. This is diagnostic plumbing for the next
    # iteration; it must never be the reason a grade iteration fails, because
    # the iteration's own pass/fail verdict is decided below either way.
    def archive_grade_logs!(grader_steps)
      interesting = grader_steps.reject { |grader| grader.state == "succeeded" }
      return if interesting.empty?

      entries = GraderLogArchive.write_all!(
        grader_steps: interesting,
        iteration: run.iteration,
        workspace_path: workspace.path,
        failure_summaries: grader_failure_summaries(interesting)
      )
      manifest = workflow.artifact(GraderLogArchive::MANIFEST_ARTIFACT_KEY).to_h
      manifest[run.iteration.to_s] = entries
      workflow.set_artifact!(GraderLogArchive::MANIFEST_ARTIFACT_KEY, manifest)

      written = entries.count { |entry| entry["unavailable_reason"].blank? }
      missing = entries.size - written
      log("[grader_collect] archived #{written} grader log(s) for iteration #{run.iteration}" \
          "#{missing.positive? ? " (#{missing} produced no output)" : ""}")
    rescue StandardError => e
      Rails.logger.warn("[GraderCollect] grade log archive failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      nil
    end

    # Asks the :grader_failure_summarizer plugins what actually failed, per
    # grader Step. This runs here rather than in Steps::Grader on purpose: by
    # the time collect runs, the grader has already announced its test output
    # and the owning plugin has ingested it, so a summarizer can read its own
    # structured records instead of re-parsing a workspace file that may not
    # be on this machine any more.
    #
    # Core never looks inside the returned lines. A summarizer that raises is
    # dropped with a warning -- one plugin's bad day does not cost the repair
    # agent the rest of its context.
    def grader_failure_summaries(grader_steps)
      providers = Syrus::PluginRegistry.providers_for(:grader_failure_summarizer)
      return {} if providers.empty?

      latest_runs = latest_runs_by_step_id(grader_steps)
      grader_steps.each_with_object({}) do |grader_step, memo|
        name = grader_step.details.to_h["name"]
        lines = providers.flat_map do |provider|
          result = Syrus::PluginInvocation.call(
            extension_point: :grader_failure_summarizer, provider:, operation: :summarize_grader_failure, on_decline: []
          ) do
            provider.summarize_grader_failure(
                grader_step: grader_step,
                run: latest_runs[grader_step.id],
                grader_name: name
            )
          end
          Array(Syrus::PluginInvocation.value(result))
        end
        memo[grader_step.id] = lines if lines.any?
      end
    end

    def reject_unexplained_empty_iteration!(grader_steps, carried_forward, target_health_skipped)
      return if grader_steps.any? || carried_forward.any? || target_health_skipped.any?

      outcome = current_iteration_fanout&.details.to_h&.dig("grader_fanout_outcome")
      return if outcome.in?(%w[no_graders_configured all_graders_skipped cached_conclusion])

      fail_with!(
        :worker_died,
        "grader fanout completed without graders or explicit skip evidence",
        evidence: { fanout_step_id: current_iteration_fanout&.id, fanout_outcome: outcome }
      )
    end

    def current_iteration_fanout
      scope = workflow.steps.where(kind: "grader_fanout")
      scope = scope.where(loop_id: step.loop_id, iteration: step.iteration) if step.loop_id.present?
      scope.order(:position).last
    end

    # Rung 0 of the attention ladder: free, deterministic adjudication before
    # the failure costs anyone anything.
    #
    # Only `inherited_grader_failure`, `reported_main_concern`,
    # `known_flaky_failure`, and `isolated_repro_dismissal` are pre-authorized
    # here. Other adjudicators still run and their verdicts are still
    # recorded, but acting on one would be a behavior change in when graders
    # are treated as authoritative -- the plan's "an adjudication never
    # applies itself" guardrail.
    def dismissed_by_rung_zero?(failed_required)
      verdict = Adjudicators.call(
        problem: Problem[:grader_failure, evidence: { grader_names: grader_names(failed_required) }],
        workflow: workflow,
        step: failed_required,
        base_sha: landing_base_sha,
        authorized: %w[inherited_grader_failure reported_main_concern known_flaky_failure isolated_repro_dismissal]
      )
      workflow.set_artifact!("rung_zero_adjudication", verdict.to_h.merge("adjudicated_at" => Time.current.iso8601))
      return false unless verdict.dismiss?

      mark_accepted_failures!(failed_required, verdict)

      case verdict.adjudicator
      when Adjudicators::InheritedGraderFailure.name
        record_inherited_main_failure!(failed_required, verdict.evidence)
      when "reported_main_concern"
        record_main_concern_verified_failure!(failed_required, verdict.evidence)
      when Adjudicators::KnownFlakyFailure.name
        record_known_flaky_failure!(failed_required, verdict.evidence)
      when Adjudicators::IsolatedReproDismissal.name
        record_isolated_repro_dismissal!(failed_required, verdict.evidence)
      end
      true
    end

    def mark_accepted_failures!(failed_required, verdict)
      failed_required.each do |grader_step|
        grader_step.update!(details: grader_step.details.to_h.merge(
          "accepted_failure" => {
            "adjudicator" => verdict.adjudicator,
            "reason" => verdict.reason,
            "accepted_at" => Time.current.iso8601
          }.compact
        ))
      end
    end

    def mark_transient_only_failure!
      step.update!(details: step.details.to_h.merge(TRANSIENT_ONLY_FAILURE_DETAIL_KEY => true))
    end

    def fail_for_infrastructure!(grader_steps, evidence: nil)
      names = grader_names(grader_steps)
      classifications = grader_steps.filter_map { |grader| infrastructure_failure_classification_for(grader) }.uniq
      # Grader outcome reasons ("timed_out") are not always the Problem's
      # canonical code ("timeout"); resolve through the aliases rather than
      # falling through to worker_died for a grader that simply timed out.
      code = classifications.filter_map { |classification| Problem::Kind.resolve(classification)&.code }.first || "worker_died"
      evidence ||= record_infrastructure_evidence!(grader_steps)
      log("[grader_collect] required graders failed due to infrastructure: #{names.join(', ')}")
      mark_transient_only_failure!
      fail_with!(code, "required graders failed due to infrastructure: #{names.join(', ')}",
                 evidence: { grader_names: names, classifications: classifications, graders: evidence })
    end

    def escalate_repeated_timeouts!(grader_steps)
      candidates = grader_steps.select do |grader|
        grader.details.to_h["required"] && grader.failed? && infrastructure_failed_step?(grader)
      end
      return [] if candidates.empty?

      escalation = GraderTimeoutEscalation.new(collect_step: step)
      repeated = escalation.repeated(candidates)
      escalation.escalate!(repeated).each do |entry|
        log(
          "[grader_collect] required grader #{entry['grader_name']} timed out again on the same tree and selection " \
          "(#{entry['timed_out_attempts']} attempt(s), #{entry['reason']}); treating it as a measured failure, not infrastructure"
        )
      end
      repeated.map(&:first)
    end

    def fail_for_repeated_timeouts!(grader_steps)
      names = grader_names(grader_steps)
      fail_with!(
        :grader_timeout_repeated,
        "required graders timed out repeatedly on the same tree: #{names.join(', ')}",
        evidence: {
          grader_names: names,
          escalations: grader_steps.map { |grader| grader.details.to_h[GraderTimeoutEscalation::DETAIL_KEY] }
        }
      )
    end

    def record_infrastructure_evidence!(grader_steps)
      evidence = grader_steps.map { |grader| infrastructure_evidence_for(grader) }
      evidence.each do |entry|
        log(
          "[grader_collect] inconclusive grader #{entry['grader_name']}: " \
          "configured_timeout=#{entry['configured_timeout_s'].inspect}s " \
          "observed_duration=#{entry['observed_duration_s'].inspect}s " \
          "process_outcome=#{entry['process_outcome']} " \
          "assertion_failures_present=#{entry['assertion_failures_present']}"
        )
      end
      workflow.set_artifact!("grader_infrastructure_failures", evidence)
      evidence
    end

    def infrastructure_evidence_for(grader)
      details = grader.details.to_h
      {
        "grader_name" => details["name"],
        "configured_timeout_s" => details["configured_timeout_s"] || details["timeout_minutes"].to_i.minutes.to_i.presence,
        "observed_duration_s" => details["duration_s"],
        "process_outcome" => details["process_outcome"] || grader_outcome_for(grader).reason,
        "assertion_failures_present" => assertion_failures_present?(grader)
      }
    end

    def grader_names(grader_steps) = grader_steps.map { |grader| grader.details["name"] }

    def record_inherited_main_failure!(failed_required, verdict_evidence)
      verdict_evidence = verdict_evidence.to_h
      classified = nil
      unless verdict_evidence.key?(:classifications) || verdict_evidence.key?("classifications")
        classified = RepairClassifiers.classify(workflow: workflow, failed_steps: failed_required)
      end
      inherited_names = verdict_evidence[:inherited_names] || verdict_evidence["inherited_names"] || classified&.inherited_names || []
      main_branch_evidence = verdict_evidence[:main_branch_evidence] || verdict_evidence["main_branch_evidence"] || classified&.evidence
      classifications = verdict_evidence[:classifications] || verdict_evidence["classifications"] || classified&.classifications || []
      workflow.set_artifact!("inherited_main_branch_grader_failure", {
        "grader_step_ids" => failed_required.map(&:id),
        "failed_names" => inherited_names,
        "evidence" => main_branch_evidence,
        "classifications" => classifications,
        "classified_at" => Time.current.iso8601
      })
      log(
        "[grader_collect] required grader failures match broken-main evidence; " \
        "treating as inherited: #{inherited_names.join(', ')}"
      )
    end

    # Surfaces a reported_main_concern dismissal the same way
    # record_inherited_main_failure! surfaces one -- an operator looking at
    # why a red required grader did not block this iteration must be able to
    # see both halves of the evidence: the agent's report_main_concern claim
    # AND the independent base_retry confirmation that actually authorized
    # treating it as pre-existing, not just the claim by itself.
    def record_main_concern_verified_failure!(failed_required, verdict_evidence)
      verdict_evidence = verdict_evidence.to_h
      base_sha = verdict_evidence[:base_sha] || verdict_evidence["base_sha"]
      base_retry_results = verdict_evidence[:base_retry_results] || verdict_evidence["base_retry_results"] || []
      names = verdict_evidence[:grader_names] || verdict_evidence["grader_names"] || grader_names(failed_required)
      workflow.set_artifact!("main_concern_verified_grader_failure", {
        "grader_step_ids" => failed_required.map(&:id),
        "grader_names" => names,
        "base_sha" => base_sha,
        "base_retry_results" => base_retry_results,
        "classified_at" => Time.current.iso8601
      })
      log(
        "[grader_collect] required grader failures were reported via report_main_concern and confirmed by an " \
        "independent base-revision retry against #{base_sha.to_s.first(9)}; treating as a warning: #{names.join(', ')}"
      )
    end

    # Surfaces an Adjudicators::KnownFlakyFailure dismissal the same way
    # record_inherited_main_failure! surfaces an inherited one -- an operator
    # looking at why a red required grader did not block landing must be able
    # to see this, not just infer it from the absence of a failure.
    def record_known_flaky_failure!(failed_required, verdict_evidence)
      verdict_evidence = verdict_evidence.to_h
      tests = (verdict_evidence[:tests] || verdict_evidence["tests"] || []).map(&:to_h)
      min_score = verdict_evidence[:min_score] || verdict_evidence["min_score"]
      workflow.set_artifact!("known_flaky_grader_failure", {
        "grader_step_ids" => failed_required.map(&:id),
        "grader_names" => grader_names(failed_required),
        "tests" => tests,
        "min_score" => min_score,
        "classified_at" => Time.current.iso8601
      })
      test_names = tests.map { |test| "#{test[:suite_name] || test['suite_name']}##{test[:name] || test['name']}" }
      log(
        "[grader_collect] required grader failures match confirmed-flaky test history; " \
        "treating as known-flaky: #{test_names.join(', ')}"
      )
    end

    # Surfaces an Adjudicators::IsolatedReproDismissal dismissal the same way
    # record_known_flaky_failure! surfaces one -- an operator looking at why
    # a red required grader did not block landing must be able to see this,
    # including the exact SHA the repro ran against.
    def record_isolated_repro_dismissal!(failed_required, verdict_evidence)
      verdict_evidence = verdict_evidence.to_h
      tests = (verdict_evidence[:tests] || verdict_evidence["tests"] || []).map(&:to_h)
      sha = verdict_evidence[:sha] || verdict_evidence["sha"]
      workflow.set_artifact!("isolated_repro_grader_failure", {
        "grader_step_ids" => failed_required.map(&:id),
        "grader_names" => grader_names(failed_required),
        "tests" => tests,
        "sha" => sha,
        "classified_at" => Time.current.iso8601
      })
      test_names = tests.map { |test| "#{test[:suite_name] || test['suite_name']}##{test[:name] || test['name']}" }
      log(
        "[grader_collect] required grader failures did not reproduce in agent-run isolated repro attempts " \
        "at #{sha.to_s.first(9)}; treating as flaky: #{test_names.join(', ')}"
      )
    end

    # Grader Steps belonging to this loop iteration, in chain order.
    # When inside a loop/retry_until the loop_id scopes to this exact
    # iteration. Without a loop (e.g. main_grader workflows that run
    # graders once without retrying), fall back to all grader Steps in
    # the workflow — there is only one iteration so no cross-iteration
    # collisions are possible.
    def current_iteration_graders
      if step.loop_id.present?
        workflow.steps
                .where(kind: "grader", loop_id: step.loop_id, iteration: step.iteration)
                .order(:position)
                .to_a
      else
        workflow.steps.where(kind: "grader").order(:position).to_a
      end
    end

    # Graders `Steps::GraderFanout` skipped this iteration because
    # `grade.rerun_only_failed` is on and they already passed last
    # iteration. They have no grader Step of their own this iteration, so
    # their prior PASSED status has to be merged back in here — otherwise a
    # still-passing required grader would silently vanish from this
    # iteration's results instead of continuing to count as passing.
    def carried_forward_grader_entries
      Array(workflow.artifact(GraderFanout::CARRIED_FORWARD_ARTIFACT_KEY))
    end

    # A CI/non-CI alias is only synthesized after its canonical execution has
    # succeeded. If the canonical grader fails, the normal required-failure
    # barrier remains authoritative and no passing alias is invented.
    def resolved_deduplicated_grader_entries(grader_steps)
      by_name = grader_steps.index_by { |grader| grader.details.to_h["name"] }
      Array(workflow.artifact(GraderFanout::DEDUPLICATED_ARTIFACT_KEY)).filter_map do |entry|
        canonical = by_name[entry["canonical_name"]]
        next unless canonical&.succeeded?

        canonical_details = canonical.details.to_h
        entry.slice("name", "required", "target_label").merge(
          "source_iteration" => step.iteration,
          "reason" => "deduplicated equivalent grader variant",
          "target_fingerprints" => canonical_details["target_fingerprints"],
          "exit_code" => canonical_details["exit_code"],
          "duration_s" => canonical_details["duration_s"],
          "log_path" => canonical_details["log_path"],
          "log_bytes" => canonical_details["log_bytes"],
          "output" => canonical_details["output"]
        ).compact
      end
    end

    def target_health_skipped_entries
      Array(workflow.artifact(GraderFanout::TARGET_HEALTH_SKIPS_ARTIFACT_KEY))
    end

    # Convenience rollup onto workflow.artifacts["iterations"] for
    # later UI / prompt consumers. Mirrors the structure that
    # Steps::Grade wrote per iteration so existing
    # Prompts::GradeFailureFeedback rendering still works during the
    # transitional period.
    # The loop that wrote workflow.artifacts["iterations"]. A merge train that
    # rebuilds starts a fresh retry_until loop whose iterations count from 1
    # again, while the array still held the previous loop's rounds. Writing
    # round 1 over index 0 left a stale, all-green "iteration 3" last, and the
    # landing_fix agent -- reading the newest iteration as the current verdict
    # -- concluded every grader passed and committed nothing, three rounds in
    # a row, while collect kept failing the same shards.
    ITERATIONS_LOOP_ARTIFACT_KEY = "iterations_loop_id".freeze

    def append_iteration_results!(grader_steps, carried_forward, target_health_skipped)
      iterations = Array(workflow.artifact("iterations"))
      recorded_loop = workflow.artifact(ITERATIONS_LOOP_ARTIFACT_KEY)
      iterations = [] if step.loop_id.present? && recorded_loop.present? && recorded_loop != step.loop_id
      index = run.iteration - 1
      # Rounds past this one belong to an earlier pass and describe a HEAD
      # that is no longer under test; this round is the newest by definition.
      iterations = iterations.first(index)
      iteration = if grader_steps.empty? && (cache_hit = workflow.artifact(GraderConclusionCache::ARTIFACT_CACHE_HIT_KEY))
        [
          {
            "name" => "cached grader conclusion",
            "required" => true,
            "status" => "passed",
            "cached" => true,
            "commit_sha" => cache_hit["commit_sha"],
            "checked_at" => cache_hit["checked_at"]
          }.compact
        ]
      else
        grader_steps.map do |g|
          details = g.details || {}
          {
            "name" => details["name"],
            "required" => details["required"],
            "status" => g.state == "succeeded" ? "passed" : "failed",
            "command" => details["command"],
            "exit_code" => details["exit_code"],
            "outcome" => grader_outcome_for(g).outcome,
            "outcome_reason" => grader_outcome_for(g).reason,
            "duration_s" => details["duration_s"],
            "timed_out" => details["timed_out"],
            "log_path" => details["log_path"],
            "log_bytes" => details["log_bytes"],
            "output" => details["output"]
          }.merge(details[GraderTimeoutEscalation::DETAIL_KEY].present? ? { "repeated_timeout" => true } : {})
        end + carried_forward.map do |entry|
          {
            "name" => entry["name"],
            "required" => entry["required"],
            "status" => "passed",
            "carried_forward" => true,
            "target_label" => entry["target_label"],
            "command" => entry["command"],
            "target_health_record_refs" => entry["target_health_record_refs"],
            "reason" => entry["reason"],
            "exit_code" => entry["exit_code"],
            "duration_s" => entry["duration_s"],
            "log_path" => entry["log_path"],
            "log_bytes" => entry["log_bytes"],
            "output" => entry["output"]
          }.compact
        end + target_health_skipped.map do |entry|
          {
            "name" => entry["name"],
            "required" => entry["required"],
            "status" => "passed",
            "target_health_skipped" => true,
            "target_label" => entry["target_label"],
            "target_health_record_id" => entry["target_health_record_id"],
            "commit_sha" => entry["commit_sha"],
            "checked_at" => entry["checked_at"],
            "reason" => entry["reason"]
          }.compact
        end
      end
      mark_repeated_grader_result!(iterations, index, iteration)
      iterations[index] = iteration
      workflow.set_artifact!("iterations", iterations)
      workflow.set_artifact!(ITERATIONS_LOOP_ARTIFACT_KEY, step.loop_id) if step.loop_id.present?
    end

    def grader_outcome_for(grader_step)
      @grader_outcomes ||= {}
      @grader_outcomes[grader_step.id] ||= GraderOutcome.for_step(grader_step)
    end

    def mark_repeated_grader_result!(iterations, index, iteration)
      previous = iterations[index - 1] if index.positive?
      return unless previous.present?

      current_signature = grader_result_signature(iteration)
      return if current_signature.empty?
      return unless current_signature == grader_result_signature(previous)

      repeated = {
        "iteration" => run.iteration,
        "previous_iteration" => run.iteration - 1,
        "signature" => current_signature,
        "recorded_at" => Time.current.iso8601
      }
      step.update!(details: step.details.to_h.merge("repeated_previous_grader_result" => repeated))
      workflow.set_artifact!(
        "repeated_grader_results",
        Array(workflow.artifact("repeated_grader_results")) + [ repeated.except("signature") ]
      )
    end

    def grader_result_signature(entries)
      Array(entries).map do |entry|
        entry = entry.to_h
        next unless entry["status"] == "failed"

        entry.slice("name", "required", "status", "command", "exit_code", "timed_out", "output").compact
      end.compact
    end

    def record_grader_loop_metrics!(grader_steps, failed_required:)
      timed_steps = grader_steps.select { |g| g.started_at && g.finished_at }
      return if timed_steps.empty?

      started_at = timed_steps.map(&:started_at).min
      finished_at = timed_steps.map(&:finished_at).max
      wall_clock_s = finished_at - started_at
      summed_duration_s = timed_steps.sum do |g|
        duration = g.details.to_h["duration_s"]
        duration.present? ? duration.to_f : (g.finished_at - g.started_at)
      end

      measurements = Array(workflow.artifact("grader_loops"))
      measurements[run.iteration - 1] = {
        "iteration" => run.iteration,
        "grader_count" => grader_steps.size,
        "started_at" => started_at.iso8601,
        "finished_at" => finished_at.iso8601,
        "wall_clock_s" => wall_clock_s.round(3),
        "summed_duration_s" => summed_duration_s.round(3),
        "failed_required_count" => failed_required.size
      }.compact
      measurements[run.iteration - 1].merge!(rollout_metrics_for(grader_steps))
      workflow.set_artifact!("grader_loops", measurements)
      LandingThroughputMetrics.record_grader_loop!(
        workflow: workflow,
        iteration: run.iteration,
        grader_count: grader_steps.size,
        started_at: started_at,
        finished_at: finished_at,
        wall_clock_s: wall_clock_s,
        summed_duration_s: summed_duration_s,
        failed_required_count: failed_required.size,
        rollout_metrics: rollout_metrics_for(grader_steps)
      )

      metrics = rollout_metrics_for(grader_steps)
      log(
        "[grader_collect] grader wall-clock #{wall_clock_s.round(1)}s vs summed duration #{summed_duration_s.round(1)}s; " \
        "worker spread #{metrics.fetch('worker_spread')} worker(s); queue wait avg #{metrics.fetch('queue_wait_avg_s')}s max #{metrics.fetch('queue_wait_max_s')}s; " \
        "prepare cache hits #{metrics.fetch('prepare_cache_hits')} misses #{metrics.fetch('prepare_cache_misses')}; " \
        "infrastructure failures #{metrics.fetch('infrastructure_failure_count')}"
      )
    end

    def rollout_metrics_for(grader_steps)
      @rollout_metrics_for ||= {}
      cache_key = grader_steps.map(&:id)
      @rollout_metrics_for[cache_key] ||= begin
        latest_runs = latest_runs_by_step_id(grader_steps)
        waits = grader_steps.filter_map { |grader| queue_wait_s(latest_runs[grader.id]) }
        worker_keys = grader_steps.filter_map { |grader| worker_key_for(grader) }.uniq
        classifications = grader_steps.filter_map do |grader|
          next unless grader.failed?

          latest_runs[grader.id]&.run_failure_classification&.classification
        end
        cache_statuses = grader_steps.filter_map { |grader| grader.details.to_h.dig("prepare_cache", "status").presence }

        {
          "queue_wait_avg_s" => rounded_average(waits),
          "queue_wait_max_s" => waits.max&.round(3) || 0.0,
          "worker_spread" => worker_keys.size,
          "worker_keys" => worker_keys,
          "prepare_cache_hits" => cache_statuses.count("hit"),
          "prepare_cache_misses" => cache_statuses.count("miss"),
          "source_snapshot_mismatch_count" => classifications.count("source_snapshot_metadata_invalid"),
          "infrastructure_failure_count" => classifications.count { |classification| infrastructure_failure_classification?(classification) }
        }
      end
    end

    def latest_runs_by_step_id(grader_steps)
      @latest_runs_by_step_id ||= {}
      ids = grader_steps.map(&:id)
      cache_key = ids.sort
      @latest_runs_by_step_id[cache_key] ||= latest_by_step_id(
        Run.where(step_id: ids).includes(:run_failure_classification).order(created_at: :desc, id: :desc)
      )
    end

    def latest_by_step_id(records)
      records.each_with_object({}) do |record, memo|
        memo[record.step_id] ||= record
      end
    end

    def queue_wait_s(latest_run)
      return unless latest_run&.created_at && latest_run&.started_at

      [ latest_run.started_at - latest_run.created_at, 0 ].max.round(3)
    end

    def worker_key_for(grader)
      storage_key = grader.details.to_h.dig("immutable_source_checkout", "worker_storage_key").presence
      storage_key ? "storage:#{storage_key}" : nil
    end

    def infrastructure_failure_classification?(classification)
      classification.to_s.in?(INFRASTRUCTURE_FAILURE_CLASSIFICATIONS)
    end

    def infrastructure_failed_step?(grader_step)
      return false unless grader_step.failed? || grader_step.cancelled?

      infrastructure_failure_classification?(infrastructure_failure_classification_for(grader_step))
    end

    def infrastructure_failure_classification_for(grader_step)
      return nil unless grader_step.failed? || grader_step.cancelled?

      run = latest_runs_by_step_id([ grader_step ])[grader_step.id]
      return nil if assertion_failures_present?(grader_step, run: run)

      classification = run&.run_failure_classification&.classification
      return classification if infrastructure_failure_classification?(classification)

      outcome = grader_outcome_for(grader_step)
      return nil if outcome.test_failed?

      outcome.reason if infrastructure_failure_classification?(outcome.reason)
    end

    def assertion_failures_present?(grader_step, run: nil)
      run ||= latest_runs_by_step_id([ grader_step ])[grader_step.id]
      TestEvidenceLookup.failed_test_cases_for(run, grader_step.details.to_h["name"]).any?
    end

    def rounded_average(values)
      return 0.0 if values.empty?

      (values.sum / values.size).round(3)
    end

    def record_grader_conclusions!(grader_steps, aggregate_status, carried_forward)
      return if grader_steps.empty? && carried_forward.empty?

      GraderConclusionCache.record!(
        workflow: workflow,
        run: run,
        step: step,
        commit_sha: current_head_sha,
        grader_steps: grader_steps,
        aggregate_status: aggregate_status,
        grader_fingerprint: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY),
        carried_forward: carried_forward
      )
    end

    def record_landing_validation!
      return if workflow.trigger_kind == "main_grader"

      head_sha = current_head_sha
      base_sha = landing_base_sha
      base_ref = landing_base_ref
      return if head_sha.blank?

      LandingValidationCache.record!(
        workflow: workflow,
        head_sha: head_sha,
        tree_sha: current_tree_sha,
        base_sha: base_sha,
        base_tree_sha: landing_base_tree_sha,
        base_ref: base_ref,
        grader_fingerprint: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY),
        changed_files_fingerprint: workflow.artifact("grade_plan_changed_files_fingerprint"),
        validation_source: landing_validation_source
      )
      record_validation_manifest!(head_sha: head_sha, base_sha: base_sha, base_ref: base_ref)
      LandingValidationPrefetcher.after_landing_graders_passed(workflow: workflow) if landing_validation_prefetch_source?
    rescue StandardError => e
      Rails.logger.warn("[GraderCollect] landing validation capture failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      nil
    end

    # The manifest is the SHA-bound, outcome-typed record the landing gate
    # and main grading consume. Unlike the cache it is NOT best-effort: a
    # missing manifest later blocks landing with an actionable reason.
    def record_validation_manifest!(head_sha:, base_sha:, base_ref:)
      nothing_ran = Array(@manifest_grader_steps).empty? && Array(@manifest_carried_forward).empty? && Array(@manifest_target_health_skipped).empty?
      # A repository with no graders still needs SHA-bound evidence that its
      # grade plan was evaluated, or the landing gate refuses it for ever.
      no_graders = nothing_ran && current_iteration_fanout&.details.to_h&.dig("grader_fanout_outcome") == "no_graders_configured"
      # A pass that reused a cached conclusion ran nothing here; the manifest
      # recorded by the workflow that actually ran the graders stays the
      # evidence (found by head SHA), rather than an empty one shadowing it.
      return if nothing_ran && !no_graders

      LandingValidationManifest.record!(
        no_graders_configured: no_graders,
        workflow: workflow,
        head_sha: head_sha,
        tree_sha: current_tree_sha,
        base_sha: base_sha,
        base_ref: base_ref,
        grader_steps: @manifest_grader_steps || [],
        carried_forward: @manifest_carried_forward || [],
        target_health_skipped: @manifest_target_health_skipped || []
      )
    end

    def landing_base_sha
      return workflow.artifact("predicted_base_sha").presence if landing_validation_child?
      return job.mergeability_base_sha.presence if workflow.trigger_kind == "auto_merge"
      return workflow.artifact("merge_train_base_sha").presence if workflow.trigger_kind == "merge_train"

      captured_base_sha = workflow.artifact(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY).presence
      return captured_base_sha if captured_base_sha

      GitRunner.new.run("rev-parse", default_branch_ref, chdir: workspace.path.to_s).strip.presence
    end

    def landing_base_ref
      return workflow.artifact("predicted_base_ref").presence if landing_validation_child?
      return job.mergeability_base_ref.presence if workflow.trigger_kind == "auto_merge"
      return merge_train_base_ref if workflow.trigger_kind == "merge_train"

      job.effective_base_branch.presence
    end

    def merge_train_base_ref
      id = workflow.artifact("merge_train_id")
      return nil if id.blank?

      MergeTrain.find_by(id: id)&.base_branch.presence
    end

    def landing_base_tree_sha
      return workflow.artifact("predicted_base_tree_sha").presence if landing_validation_child?

      nil
    end

    def landing_validation_source
      landing_validation_child? ? "speculative_landing" : "graders"
    end

    def landing_validation_prefetch_source?
      workflow.work_definition.landing_validation_prefetch_source?
    end

    def landing_validation_child?
      workflow.work_definition.landing_validation_child?
    end

    def current_head_sha
      return @current_head_sha if defined?(@current_head_sha)

      @current_head_sha =
        workflow.artifact(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY).presence ||
        GitRunner.new.run("rev-parse", "HEAD", chdir: workspace.path.to_s).strip
    rescue StandardError => e
      Rails.logger.warn("[GraderCollect] current HEAD capture failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      @current_head_sha = nil
    end

    def current_tree_sha
      return @current_tree_sha if defined?(@current_tree_sha)

      @current_tree_sha = GitRunner.new.run("rev-parse", "HEAD^{tree}", chdir: workspace.path.to_s).strip
    rescue StandardError => e
      Rails.logger.warn("[GraderCollect] current tree capture failed for Workflow ##{workflow.id}: #{e.class}: #{e.message}")
      @current_tree_sha = nil
    end
  end
end
