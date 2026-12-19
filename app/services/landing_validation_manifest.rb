# SHA-bound validation manifest: the evidence a landing decision consumed,
# in the same vocabulary main grading later uses.
#
# Written by Steps::GraderCollect when a landing-phase grade passes, one per
# Workflow, under ARTIFACT_KEY. It records the exact integration/head SHA,
# the source snapshot, one entry per grader target (typed GraderOutcome plus
# the command/environment/input fingerprints and whether failure-or-pass
# evidence exists), and the CI-phase target set that main grading will select
# for the same diff (so the two can be compared without reading logs).
#
# Three consumers:
#   * .verify / .evidence_for -- the landing gate. A required result that is
#     missing, inconclusive, infrastructure-exhausted, from another SHA, or
#     without evidence blocks landing with an actionable reason.
#   * .compare_with_main -- main grading attributes every selected target to
#     matching pre-merge evidence or an explicit post-merge delta.
#   * .diagnostics -- operator API/UI payload; no raw-log archaeology.
class LandingValidationManifest
  ARTIFACT_KEY = "landing_validation_manifest".freeze
  CI_TARGET_SET_ARTIFACT_KEY = "landing_ci_phase_target_set".freeze
  PARITY_ARTIFACT_KEY = "main_grading_parity".freeze
  VERSION = 1

  # Result is an acceptable landing outcome only when conclusive-green.
  # Everything else blocks and names its reason.
  BLOCKER_CODES = %w[
    manifest_missing
    sha_mismatch
    required_result_missing
    required_result_inconclusive
    required_result_infrastructure_failed
    required_result_failed
    required_result_cancelled
    required_evidence_missing
    source_snapshot_mismatch
    ci_phase_target_set_unavailable
    ci_phase_target_not_validated
  ].freeze

  Blocker = Data.define(:code, :message, :target) do
    def to_h = { "code" => code, "message" => message, "target" => target }.compact
  end

  Verdict = Data.define(:ok, :binding, :manifest, :blockers) do
    def ok? = ok

    def reason
      return nil if ok?

      blockers.map(&:message).join("; ")
    end
  end

  class << self
    # --- building -----------------------------------------------------

    def build(workflow:, head_sha:, tree_sha:, base_sha:, base_ref:, grader_steps:, carried_forward: [], target_health_skipped: [], no_graders_configured: false)
      targets = grader_steps.map { |grader| step_entry(grader, head_sha) }
      targets.concat(Array(carried_forward).map { |entry| reused_entry(entry, "carried_forward", head_sha) })
      targets.concat(Array(target_health_skipped).map { |entry| reused_entry(entry, "target_health", head_sha) })

      {
        "version" => VERSION,
        "head_sha" => head_sha.to_s.presence,
        "tree_sha" => tree_sha.to_s.presence,
        "base_sha" => base_sha.to_s.presence,
        "base_ref" => base_ref.to_s.presence,
        "trigger_kind" => workflow.trigger_kind,
        "phase" => workflow.artifact("grade_phase").presence,
        "grader_fingerprint" => workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY).presence,
        "changed_files_fingerprint" => workflow.artifact("grade_plan_changed_files_fingerprint").presence,
        "source_snapshot" => source_snapshot_for(grader_steps),
        "targets" => targets,
        "ci_phase_target_set" => workflow.artifact(CI_TARGET_SET_ARTIFACT_KEY),
        "no_graders_configured" => (true if no_graders_configured),
        "recorded_at" => Time.current.iso8601
      }.compact
    end

    def record!(workflow:, **attrs)
      manifest = build(workflow: workflow, **attrs)
      workflow.set_artifact!(ARTIFACT_KEY, manifest)
      manifest
    end

    # Re-binds an existing manifest to a new SHA when the operator-trusted
    # clean-rebase carry-forward moved the validation. The original SHA is
    # kept so the diagnostics never pretend the new SHA ran the graders.
    def carry_forward!(workflow:, manifest:, head_sha:, tree_sha:, base_sha:, base_ref:)
      carried = manifest.to_h.merge(
        "head_sha" => head_sha.to_s,
        "tree_sha" => tree_sha.to_s.presence,
        "base_sha" => base_sha.to_s.presence,
        "base_ref" => base_ref.to_s.presence,
        "carried_from_sha" => manifest["carried_from_sha"].presence || manifest["head_sha"],
        "binding" => "clean_rebase_carry_forward",
        "recorded_at" => Time.current.iso8601
      ).compact
      workflow.set_artifact!(ARTIFACT_KEY, carried)
      carried
    end

    # Carry the manifest of the workflow whose green grade the clean-rebase
    # carry-forward trusted (LandingValidationCache.carry_forward_source_for)
    # onto the rebased SHA. No-op when that grade predates manifests, in which
    # case landing blocks with `manifest_missing` and the SHA is re-graded.
    def carry_forward_from!(workflow:, source_workflow:, head_sha:, tree_sha:, base_sha:, base_ref:)
      manifest = source_workflow&.artifact(ARTIFACT_KEY)
      return nil unless manifest.is_a?(Hash)

      carry_forward!(workflow: workflow, manifest: manifest, head_sha: head_sha, tree_sha: tree_sha, base_sha: base_sha, base_ref: base_ref)
    end

    # --- verification -------------------------------------------------

    def verify(manifest, expected_sha:, expected_snapshot_sha: nil)
      return blocked("manifest_missing", "no landing validation manifest recorded for #{short(expected_sha)}; re-run landing validation") unless manifest.is_a?(Hash)

      binding = manifest["binding"].presence || "exact_head"
      blockers = []
      if manifest["head_sha"].to_s != expected_sha.to_s && binding == "exact_head"
        blockers << Blocker.new("sha_mismatch", "validation evidence is for #{short(manifest["head_sha"])}, not the landing SHA #{short(expected_sha)}", nil)
      end
      snapshot_sha = manifest.dig("source_snapshot", "source_sha")
      if snapshot_sha.present? && binding == "exact_head" && snapshot_sha != expected_sha.to_s
        blockers << Blocker.new("source_snapshot_mismatch", "graders ran against snapshot #{short(snapshot_sha)}, not #{short(expected_sha)}", nil)
      end

      if manifest["no_graders_configured"] == true
        # A repository whose grade plan has no graders has nothing to record a
        # required result for. The manifest still proves that the plan for
        # exactly this SHA was evaluated and found empty -- so it may list no
        # targets, and only exact-head binding holds: a rebase can bring the
        # base's graders in, and those must run.
        blockers << Blocker.new("no_graders_manifest_has_targets", "a manifest recorded as having no graders lists grader results", nil) if Array(manifest["targets"]).any?
        blockers << Blocker.new("no_graders_not_exact", "a no-graders manifest is only evidence for the SHA it was recorded at; re-run landing validation", nil) unless binding == "exact_head"
      else
        required = Array(manifest["targets"]).select { |target| target["required"] }
        blockers << Blocker.new("required_result_missing", "manifest records no required grader results", nil) if required.empty?
        required.each { |target| blockers.concat(target_blockers(target, expected_sha, binding)) }
      end
      blockers.concat(ci_phase_blockers(manifest))

      Verdict.new(blockers.empty?, binding, manifest, blockers)
    end

    # Finds the manifest that justifies landing `sha` for this Job: the one
    # recorded for exactly that SHA, which includes an explicit, operator-
    # trusted clean-rebase carry-forward re-bound to it (`carry_forward!`).
    # Evidence for any other SHA -- even one with an identical tree -- is never
    # promoted to exact-SHA evidence; the tree may be reused only by re-grading.
    def evidence_for(job:, sha:, tree_sha: nil)
      manifests = manifests_for(job.workflows)
      return verify(nil, expected_sha: sha) if manifests.empty?

      exact = manifests.find { |manifest| manifest["head_sha"] == sha.to_s }
      return verify(exact, expected_sha: sha) if exact

      stale = manifests.first
      same_tree = tree_sha.present? && stale["tree_sha"] == tree_sha.to_s
      blocked(
        "sha_mismatch",
        "validation evidence is for #{short(stale["head_sha"])}, not the landing SHA #{short(sha)}; " \
        "#{same_tree ? "the tree is identical but SHA-bound evidence is required, so re-run landing validation" : "the branch moved after grading"}",
        manifest: stale
      )
    end

    # Returns the Verdict; callers decide how to fail.
    def gate(job:, sha:, tree_sha: nil, workflow: nil)
      verdict = evidence_for(job: job, sha: sha, tree_sha: tree_sha)
      workflow&.set_artifact!("landing_parity_gate", gate_payload(verdict, sha))
      verdict
    end

    # --- main grading parity -----------------------------------------

    # `selections` are Steps::GraderFanout::TARGET_SELECTIONS_ARTIFACT_KEY
    # entries recorded by the main grader workflow.
    def compare_with_main(manifest:, selections:, main_sha:)
      selected = Array(selections).select { |entry| entry["affected"] }
      return { "status" => "no_manifest", "main_sha" => main_sha, "attributed" => [], "deltas" => selected.map { |e| delta(e, "no_pre_merge_evidence") } } unless manifest.is_a?(Hash)

      evidence = Array(manifest["targets"]).index_by { |target| target["target_label"] }
      attributed = []
      deltas = []
      selected.each do |entry|
        prior = evidence[entry["target_label"]]
        reason = mismatch_reason(prior, entry)
        if reason
          deltas << delta(entry, reason)
        else
          attributed << { "target_label" => entry["target_label"], "name" => entry["name"], "pre_merge_outcome" => prior["outcome"], "evidence_source" => prior["source"] }
        end
      end

      {
        "status" => deltas.empty? ? "matched" : "delta",
        "main_sha" => main_sha,
        "manifest_sha" => manifest["head_sha"],
        "attributed" => attributed,
        "deltas" => deltas
      }
    end

    def record_main_parity!(workflow:, manifest:, selections:, main_sha:)
      result = compare_with_main(manifest: manifest, selections: selections, main_sha: main_sha)
      workflow.set_artifact!(PARITY_ARTIFACT_KEY, result)
      result
    end

    # Manifest that justified the merge which produced `main_sha`, found by
    # the landed SHA recorded on the Job (or the train's integration SHA).
    def manifest_for_landed_sha(repository:, sha:)
      return nil if sha.blank?

      job = repository.jobs.where(landed_sha: sha).order(id: :desc).first
      if job
        manifest = manifests_for(job.workflows).first
        return manifest if manifest
      end

      landable = LandedCommit.where(sha: sha).order(id: :desc).first&.landable
      return nil unless landable.is_a?(MergeTrain)

      workflows = Workflow.where(job_id: landable.members.pluck(:job_id)).includes(:workflow_artifact_values).reorder(id: :desc).select do |workflow|
        workflow.artifact("merge_train_id").to_s == landable.id.to_s
      end
      manifests_for(workflows).first
    end

    # Targets the CI phase will select for main that the landing-phase
    # results do not cover. Surfaced before merge so they are run (by main
    # grading) and named, never silently assumed green.
    def ci_delta(manifest)
      return [] unless manifest.is_a?(Hash)

      # An accepted failure covers its target here exactly as it satisfies the
      # per-target gate (target_blockers); otherwise the main-grading contract
      # refused a train the collect and the gate had both let through.
      covered = Array(manifest["targets"]).select { |t| covers_ci_target?(t) }.to_set { |t| t["target_label"] }
      Array(manifest.dig("ci_phase_target_set", "targets")).select { |t| t["affected"] && !covered.include?(t["target_label"]) }
                                                              .map { |t| delta(t, "ci_phase_target_not_validated_pre_merge") }
    end

    def covers_ci_target?(target)
      target["outcome"] == GraderOutcome::PASSED ||
        (target["outcome"] == GraderOutcome::TEST_FAILED &&
          (target["accepted_failure"].present? || target["outcome_override_id"].present?))
    end

    # --- diagnostics --------------------------------------------------

    def diagnostics(workflow)
      manifest = workflow.artifact(ARTIFACT_KEY)
      gate = workflow.artifact("landing_parity_gate")
      parity = workflow.artifact(PARITY_ARTIFACT_KEY)
      return nil unless manifest.is_a?(Hash) || gate || parity

      {
        "manifest" => manifest.is_a?(Hash) ? summarize(manifest) : nil,
        "landing_gate" => gate,
        "main_parity" => parity
      }.compact
    end

    private

    # Newest-first manifests. Relations preload artifact values so reading
    # one artifact per workflow is not one query per workflow.
    def manifests_for(workflows)
      workflows = workflows.includes(:workflow_artifact_values).reorder(id: :desc) if workflows.respond_to?(:includes)
      Array(workflows).filter_map do |workflow|
        manifest = workflow.artifact(ARTIFACT_KEY)
        manifest if manifest.is_a?(Hash)
      end
    end

    # Fail closed on the main-grading contract: an unresolvable CI-phase target
    # set, or an affected required CI target with no passing landing evidence,
    # blocks landing. (Landing fan-out runs required CI-phase targets itself --
    # see LandingGraderPlan -- so this normally only fires on a failure.)
    def ci_phase_blockers(manifest)
      ci_set = manifest["ci_phase_target_set"]
      return [] unless ci_set.is_a?(Hash)

      if ci_set["unavailable"].present?
        return [ Blocker.new("ci_phase_target_set_unavailable", "could not resolve the target set main grading will run (#{ci_set["unavailable"]}); fix the grader configuration and re-run landing validation", nil) ]
      end

      ci_delta(manifest).filter_map do |entry|
        target = Array(ci_set["targets"]).find { |t| t["target_label"] == entry["target_label"] }
        next unless target && target["required"]

        Blocker.new("ci_phase_target_not_validated", "#{entry["name"]} is required by main grading for this change but has no passing landing result", entry["name"])
      end
    end

    def summarize(manifest)
      {
        "head_sha" => manifest["head_sha"],
        "base_sha" => manifest["base_sha"],
        "binding" => manifest["binding"] || "exact_head",
        "carried_from_sha" => manifest["carried_from_sha"],
        "source_snapshot" => manifest["source_snapshot"],
        "recorded_at" => manifest["recorded_at"],
        "targets" => Array(manifest["targets"]).map { |t| t.slice("name", "target_label", "required", "outcome", "reason", "source", "has_evidence") },
        "ci_phase_target_count" => Array(manifest.dig("ci_phase_target_set", "targets")).size
      }
    end

    def gate_payload(verdict, sha)
      {
        "ok" => verdict.ok?,
        "sha" => sha.to_s,
        "binding" => verdict.binding,
        "blockers" => verdict.blockers.map(&:to_h),
        "post_merge_delta" => ci_delta(verdict.manifest),
        "checked_at" => Time.current.iso8601
      }
    end

    def blocked(code, message, manifest: nil)
      Verdict.new(false, nil, manifest, [ Blocker.new(code, message, nil) ])
    end

    def target_blockers(target, expected_sha, binding)
      label = target["name"].presence || target["target_label"]
      outcome = target["outcome"]
      case outcome
      when GraderOutcome::PASSED
        if binding == "exact_head" && target["source_sha"].present? && target["source_sha"] != expected_sha.to_s
          [ Blocker.new("sha_mismatch", "#{label} passed on #{short(target["source_sha"])}, not #{short(expected_sha)}", label) ]
        elsif !target["has_evidence"]
          [ Blocker.new("required_evidence_missing", "#{label} passed without command/environment fingerprints or a recorded command; cannot prove which semantics ran", label) ]
        else
          []
        end
      when GraderOutcome::INCONCLUSIVE
        [ Blocker.new("required_result_inconclusive", "#{label} was inconclusive (#{target["reason"]}); re-run it rather than landing on missing evidence", label) ]
      when GraderOutcome::INFRASTRUCTURE_FAILED
        [ Blocker.new("required_result_infrastructure_failed", "#{label} could not run (#{target["reason"]}); this is an infrastructure problem, not a code verdict -- retry validation", label) ]
      when GraderOutcome::TEST_FAILED
        # grader_collect's rung-zero adjudication (confirmed-flaky history, a
        # failure inherited from main, ...) or an exact-evidence outcome
        # override accepted this failure and passed the collect; the gate
        # honours that decision instead of re-litigating it.
        # It is held to the same SHA binding and fingerprint evidence as a pass
        # (formal/SyrusModel/ValidationGate.lean, `targetOk`).
        if target["accepted_failure"].present? || target["outcome_override_id"].present?
          if binding == "exact_head" && target["source_sha"].present? && target["source_sha"] != expected_sha.to_s
            return [ Blocker.new("sha_mismatch", "#{label} failure was accepted on #{short(target["source_sha"])}, not #{short(expected_sha)}", label) ]
          end
          return [ Blocker.new("required_evidence_missing", "#{label} failure was accepted without command/environment fingerprints; cannot prove which semantics ran", label) ] unless target["has_evidence"]

          return []
        end

        [ Blocker.new("required_result_failed", "#{label} failed", label) ]
      when GraderOutcome::CANCELLED
        [ Blocker.new("required_result_cancelled", "#{label} was cancelled before producing a result", label) ]
      else
        [ Blocker.new("required_result_missing", "#{label} has no recorded outcome", label) ]
      end
    end

    def step_entry(grader, head_sha)
      details = grader.details.to_h
      result = GraderOutcome.for_step(grader)
      fingerprints = details["target_fingerprints"].to_h
      {
        "name" => details["name"],
        "target_label" => details["target_label"].presence || "//:grade/#{details["name"]}",
        "required" => !!details["required"],
        "outcome" => result.outcome,
        "reason" => result.reason,
        "source" => "ran",
        "source_sha" => details.dig("source_snapshot", "source_sha").presence,
        "source_binding" => details.dig("source_snapshot", "source_sha").present? ? "source_snapshot" : "workspace_head",
        "command_fingerprint" => fingerprints["command_fingerprint"],
        "environment_fingerprint" => fingerprints["environment_fingerprint"],
        "input_fingerprint" => fingerprints["input_fingerprint"],
        "has_evidence" => evidence?(details, fingerprints),
        "accepted_failure" => details.dig("accepted_failure", "adjudicator").presence,
        "outcome_override_id" => details.dig("outcome_override", "id")
      }.compact
    end

    def reused_entry(entry, source, _head_sha)
      entry = entry.to_h.stringify_keys
      fingerprints = entry["target_fingerprints"].to_h
      {
        "name" => entry["name"],
        "target_label" => entry["target_label"].presence || "//:grade/#{entry["name"]}",
        "required" => entry.key?("required") ? !!entry["required"] : true,
        "outcome" => GraderOutcome::PASSED,
        "reason" => source,
        "source" => source,
        "source_binding" => source,
        "command_fingerprint" => fingerprints["command_fingerprint"],
        "environment_fingerprint" => fingerprints["environment_fingerprint"],
        "input_fingerprint" => fingerprints["input_fingerprint"],
        "has_evidence" => fingerprints["command_fingerprint"].present? && fingerprints["environment_fingerprint"].present?
      }.compact
    end

    def evidence?(_details, fingerprints)
      fingerprints["command_fingerprint"].present? && fingerprints["environment_fingerprint"].present?
    end

    def source_snapshot_for(grader_steps)
      grader_steps.each do |grader|
        snapshot = grader.details.to_h["source_snapshot"]
        return snapshot.slice("source_sha", "tree_sha", "fingerprint") if snapshot.is_a?(Hash) && snapshot["source_sha"].present?
      end
      nil
    end

    # Why a main-selected target cannot reuse its pre-merge evidence.
    def mismatch_reason(prior, entry)
      return "not_selected_pre_merge" unless prior
      return "pre_merge_#{prior["outcome"]}" unless prior["outcome"] == GraderOutcome::PASSED

      fingerprints = entry["target_fingerprints"].to_h
      return "command_fingerprint_changed" if differs?(prior["command_fingerprint"], fingerprints["command_fingerprint"])
      return "environment_fingerprint_changed" if differs?(prior["environment_fingerprint"], fingerprints["environment_fingerprint"])

      nil
    end

    # A missing fingerprint on either side cannot prove parity.
    def differs?(left, right)
      left.blank? || right.blank? || left != right
    end

    def delta(entry, reason)
      { "target_label" => entry["target_label"], "name" => entry["name"], "reason" => reason }
    end

    def short(sha) = sha.to_s.first(7).presence || "unknown"
  end
end
