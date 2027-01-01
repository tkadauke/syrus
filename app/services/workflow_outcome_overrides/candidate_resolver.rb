module WorkflowOutcomeOverrides
  # Reconstructs override candidates from the same persisted evidence consumed
  # by the gate integrations. Callers never get to submit their own evidence.
  class CandidateResolver
    class NotFound < KeyError; end

    def self.for_job(job) = new(job).candidates

    def initialize(job)
      @job = job
    end

    def inspection
      denied_reviews = []
      available = candidates { |denial| denied_reviews << denial }
      { candidates: available.map { |candidate| block_given? ? yield(candidate) : candidate.as_json }, denied_reviews: }
    end

    def candidates(&on_denial)
      workflows = job.workflows.includes(:job, :workflow_artifact_values, steps: [ :runs, :next_step ]).reorder(created_at: :desc)
      latest = workflows.max_by(&:id)
      workflows.flat_map do |workflow|
        grader_candidates(workflow) + review_candidates(workflow, latest: workflow == latest, &on_denial)
      end
    end

    def find!(fingerprint_digest)
      candidates.find { |candidate| candidate.fingerprint.digest == fingerprint_digest.to_s } ||
        raise(NotFound, "override candidate is stale or unavailable")
    end

    private

    attr_reader :job

    def grader_candidates(workflow)
      graders = workflow.steps.select { |step| step.kind.in?(%w[grader preflight_grader]) }
      required_plan = graders.select { |step| step.details.to_h["required"] }.map do |step|
        details = step.details.to_h
        { "grader_key" => details["target_label"].presence || details["name"],
          "command_fingerprint" => details.dig("target_fingerprints", "command_fingerprint"), "required" => true }
      end.sort_by { |entry| entry["grader_key"].to_s }

      graders.filter_map do |step|
        next unless step.failed? && step.details.to_h["required"]
        next if step.details.to_h.dig("outcome_override", "effective_outcome") == "accepted_failure"

        result = GraderResult.new(
          workflow:, grader_step: step,
          candidate_head_sha: workflow.artifact(GraderConclusionCache::ARTIFACT_HEAD_SHA_KEY),
          candidate_tree_sha: step.details.to_h.dig("source_snapshot", "tree_sha"),
          candidate_base_sha: workflow.artifact(GraderConclusionCache::ARTIFACT_BASE_SHA_KEY),
          grader_plan_digest: workflow.artifact(GraderConclusionCache::ARTIFACT_FINGERPRINT_KEY),
          required_grader_plan: required_plan
        )
        failure = result.failure.merge(gate_kind: result.gate_kind)
        next unless GateRegistry.default.fetch(result.gate_kind).overridable_failure?(failure)

        Candidate.new(workflow:, step:, gate_failure: failure,
          label: step.details.to_h["display_name"].presence || result.gate_identity,
          consequence: "This failed grader will remain recorded as failed, overridden, and the workflow may advance.")
      end
    end

    def review_candidates(workflow, latest:)
      current_head = Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(workflow) if latest && !job.closed? &&
        workflow.steps.any? { |step| step.failed? || step.kind == "review_panel_collect" }
      workflow.steps.filter_map do |review_step|
        details = review_step.details.to_h
        review_kind = details["panel_review_kind"].presence || review_step.kind
        next unless Step::Kind.review_gate_for(review_kind)
        reviewer = ReviewGate.new(workflow, review_step)
        gate = reviewer.candidate(current_head:) if latest && !job.closed?
        if latest && workflow.failed? && review_step.failed? && !job.closed?
          next [ gate ] if gate

          yield reviewer.denial if reviewer.denial && block_given?
          # A denied skip does not settle individual panel votes. Recovery and the graph
          # can still offer their independent, evidence-bound decisions.
          next unless review_step.kind == "review_panel_collect" && current_head.present? &&
            details["reviewed_head_sha"] == current_head && !details["review_evidence_superseded"] &&
            details["technically_overridable"] != false
        end
        next if details["panel_fanout"] || details["skip_reason"] == "operator_review_skip"
        next if details["panel_member"]

        artifact_key = Step::Kind.fetch(review_kind).review_gate.fetch(:artifact_key)
        entries = Array(workflow.artifact(artifact_key))
        if review_step.kind == "review_panel_collect"
          aggregate = entries.reverse.find do |entry|
            entry["aggregate"] && entry["iteration"].to_i == review_step.iteration && entry["panel_id"] == details["panel_id"]
          end
          next if aggregate && aggregate["effective_verdict"] == "approved" && aggregate["outcome_override_id"]
        end
        votes = entries.select do |vote|
          vote["iteration"].to_i == review_step.iteration && !vote["aggregate"] &&
            (review_step.kind != "review_panel_collect" || vote["panel_id"] == details["panel_id"])
        end
        members = votes.filter_map do |vote|
          next if vote["effective_verdict"] == "approved" || vote["skip_reason"] == "operator_review_skip"
          next unless vote["verdict"].in?(%w[needs_work skipped]) && details["reviewed_head_sha"].present?

          gate_kind = vote["verdict"] == "skipped" ? "reviewer_infrastructure" : "review"
          identity = ReviewVerdict.gate_identity(review_kind:, panel_id: details["panel_id"], vote:)
          failure = {
            outcome: "failed", technically_overridable: true, structural: false,
            gate_kind:, gate_identity: identity, evidence_digest: ReviewVerdict.evidence_digest(vote),
            candidate_head_sha: details["reviewed_head_sha"], candidate_tree_sha: nil,
            candidate_base_sha: nil, plan_version: nil,
            prompt_version: vote["prompt_version"].presence || review_kind
          }
          consequence = if workflow.failed? && review_step.failed?
            I18n.t("repairs.failed_panel_member_effect")
          else
            I18n.t("repairs.review_member_effect")
          end
          Candidate.new(workflow:, step: review_step, gate_failure: failure, label: identity, consequence:)
        end
        [ gate, *members ].compact
      end.flatten
    end
  end
end
