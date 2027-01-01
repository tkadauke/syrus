module WorkflowOutcomeOverrides
  class ReviewGate
    UNAVAILABLE = %w[review_evidence_capture_failed review_execution_unavailable missing_required_tool_call].freeze
    SKIPS = %w[optional_review required_review].freeze

    def initialize(workflow, step)
      @workflow = workflow
      @step = step
    end

    def candidate(current_head:)
      return unless step.failed? || step.kind == "review_panel_collect"
      return unless Step::Kind.review_gate_for(kind)
      return deny(:panel) if details["panel_member"] && !Array(details.dig("panel_execution", "members")).one?
      return deny(:panel) if details["panel_fanout"]
      return deny(:revision) if details["review_evidence_superseded"] || head.blank? || head != current_head
      return deny(:restricted) if details["technically_overridable"] == false

      if workflow.failed? && step.failed?
        skip_candidate
      elsif !workflow.terminal? && step.succeeded? && step.kind == "review_panel_collect"
        panel_candidate
      end
    end

    attr_reader :denial

    def consume!(override)
      current = if workflow.latest_for_job? && !workflow.job.closed?
        candidate(current_head: Workflows::ImmutableReviewHeadBarrier.reviewed_head_sha(workflow))
      end
      unless current && current.fingerprint.digest == override.fingerprint_digest && override.consume!(current.fingerprint)
        raise Resumer::ResumeFailed, I18n.t("repairs.choice_stale")
      end
      record_skip!(override) if SKIPS.include?(current.gate_failure[:gate_kind])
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

    def deny(code, message = nil)
      @denial = { step_id: step.id, label: Step::Kind.label_for(kind), reason_code: code,
                  message: message.presence || I18n.t("repairs.review_denials.#{code}") }
      nil
    end

    def skip_candidate
      snapshots = Array(workflow.artifact("review_gate_contributions")).select { |item| item["step_kind"] == kind }
      required = snapshots.any? { |item| item["required"] != false } || details["required"] == true
      return deny(:unknown_requirement) unless required || details["required"] == false || snapshots.any?

      run = step.latest_run
      return deny(:run) unless run&.failed?

      code = run.run_diagnostic&.problem_code.presence || run.run_failure_classification&.classification ||
        (details["failure_code"] unless step.runs.where.not(id: run.id).exists?)
      return deny(:failure) unless UNAVAILABLE.include?(code)

      key = Step::Kind.fetch(kind).review_gate.fetch(:artifact_key)
      entries = Array(workflow.artifact(key)).select do |entry|
        entry["iteration"].to_i == step.iteration && entry["panel_id"] == details["panel_id"]
      end
      return deny(:verdict) if entries.any? { |entry| entry["verdict"] == "needs_work" }
      return deny(:target) unless RetryFailedStepEnqueuer.failed_step_for(workflow) == step

      availability = Repairs::Availability.new(workflow.job, workflow:).operator_retry(:override_gate)
      return deny(:retry, availability.message) unless availability.available?

      build(required ? "required_review" : "optional_review",
        { "run_id" => run.id, "code" => code, "details" => details, "entries" => entries, "snapshots" => snapshots })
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
      Candidate.new(workflow:, step:, gate_failure: failure, label: I18n.t("repairs.#{gate}", kind: Step::Kind.label_for(kind)),
        consequence: I18n.t("repairs.#{gate}_effect", sha: head))
    end
  end
end
