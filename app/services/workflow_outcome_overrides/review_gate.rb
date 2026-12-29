module WorkflowOutcomeOverrides
  class ReviewGate
    UNAVAILABLE = %w[review_evidence_capture_failed review_execution_unavailable].freeze

    def initialize(workflow, step)
      @workflow = workflow
      @step = step
    end

    def candidate(current_head:)
      return unless step.failed? || step.kind == "review_panel_collect"
      # Only the original inline reviewer retains the admission decision.
      # Fanout children delegate their outcome to a separate collector.
      return if details["panel_member"] && !Array(details.dig("panel_execution", "members")).one?
      return if details["panel_fanout"] || details["review_evidence_superseded"]
      return if step.details.to_h["technically_overridable"] == false
      return unless head.present? && head == current_head
      return unless Step::Kind.review_gate_for(kind)

      if workflow.failed? && step.failed?
        skip_candidate
      elsif !workflow.terminal? && step.succeeded? && step.kind == "review_panel_collect"
        panel_candidate
      end
    end

    def consume!(override)
      current = if workflow.latest_for_job? && !workflow.job.closed?
        candidate(current_head: Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(workflow))
      end
      unless current && current.fingerprint.digest == override.fingerprint_digest && override.consume!(current.fingerprint)
        raise Resumer::ResumeFailed, I18n.t("repairs.choice_stale")
      end
      record_skip!(override) if current.gate_failure[:gate_kind] == "optional_review"
    end

    private

    # The loop dispatcher reads the last verdict even on a skipped Step.
    # Preserve earlier votes and bind this exit to the exact failed attempt.
    def record_skip!(override)
      artifact_key = Step::Kind.fetch(kind).review_gate.fetch(:artifact_key)
      ReviewEvidence::ArtifactUpdate.call!(workflow:, artifact_key:) do |entries|
        entries << details.slice("panel_id", "provider", "model").merge(
          "iteration" => step.iteration, "step_id" => step.id, "run_id" => step.latest_run.id,
          "reviewed_head_sha" => head, "verdict" => "skipped", "skipped" => true,
          "skip_reason" => "operator_review_skip", "outcome_override_id" => override.id
        )
      end
    end

    attr_reader :workflow, :step

    def details = step.details.to_h
    def kind = details["panel_review_kind"].presence || step.kind
    def head = details["reviewed_head_sha"]

    def skip_candidate
      snapshots = Array(workflow.artifact("review_gate_contributions")).select { |item| item["step_kind"] == kind }
      return if snapshots.any? { |item| item["required"] != false } || details["required"] == true
      return unless details["required"] == false || snapshots.any?

      run = step.latest_run
      return unless run&.failed?

      code = run.run_diagnostic&.problem_code.presence || run.run_failure_classification&.classification ||
        (details["failure_code"] unless step.runs.where.not(id: run.id).exists?)
      return unless UNAVAILABLE.include?(code)
      return unless RetryFailedStepEnqueuer.failed_step_for(workflow) == step
      return unless Repairs::Availability.new(workflow.job, workflow:).operator_retry(:override_gate).available?

      build("optional_review", { "run_id" => run.id, "code" => code, "details" => details })
    end

    def panel_candidate
      return unless details["panel_id"].present? && step.loop_id.present?
      return unless step.next_step&.loop_id == step.loop_id && step.next_step.queued?
      key = Step::Kind.fetch(kind).review_gate.fetch(:artifact_key)
      entries = Array(workflow.artifact(key)).select do |entry|
        entry["panel_id"] == details["panel_id"] && entry["iteration"].to_i == step.iteration
      end
      aggregate = entries.last
      return unless aggregate && aggregate["aggregate"] && aggregate["reviewed_head_sha"] == head
      return unless (aggregate["effective_verdict"] || aggregate["verdict"]) == "needs_work"
      return unless entries.any? { |vote| !vote["aggregate"] && vote["verdict"] == "needs_work" }

      build("review_panel", { "entries" => entries, "details" => details })
    end

    def build(gate, evidence)
      identity = [ workflow.job.repository_id, kind, details["panel_id"], step.id ].compact.join(":")
      failure = {
        outcome: "failed", technically_overridable: true, structural: false,
        gate_kind: gate, gate_identity: identity, candidate_head_sha: head, prompt_version: kind,
        evidence_digest: ReviewVerdict.evidence_digest(evidence)
      }
      Candidate.new(workflow:, step:, gate_failure: failure, label: I18n.t("repairs.#{gate}", kind:),
        consequence: I18n.t("repairs.#{gate}_effect", sha: head))
    end
  end
end
