require "digest"

module WorkflowOutcomeOverrides
  class ReviewVerdict
    def self.apply!(workflow:, collector_step:, review_kind:, panel_id:, reviewed_head_sha:, vote:)
      new(
        workflow:, collector_step:, review_kind:, panel_id:,
        reviewed_head_sha:, vote: vote.to_h.stringify_keys
      ).apply!
    end

    def initialize(workflow:, collector_step:, review_kind:, panel_id:, reviewed_head_sha:, vote:)
      @workflow = workflow
      @collector_step = collector_step
      @review_kind = review_kind.to_s
      @panel_id = panel_id.to_s
      @reviewed_head_sha = reviewed_head_sha.to_s
      @vote = vote
    end

    def apply!
      return vote unless vote["verdict"].in?(%w[needs_work skipped])
      return vote if reviewed_head_sha.blank?

      override = WorkflowOutcomeOverride.where(
        workflow_id: workflow.id, fingerprint_digest: current_fingerprint.digest,
        consumed_at: nil, invalidation_cause: nil
      ).first
      return vote unless override

      return vote unless override.consume!(override.fingerprint)

      vote.merge(
        "effective_verdict" => "approved",
        "outcome_override_id" => override.id,
        "original_verdict" => vote["verdict"]
      )
    end

    def self.gate_identity(review_kind:, panel_id:, vote:)
      vote = vote.to_h.stringify_keys
      member = [ vote["provider"], vote["model"] ].compact_blank.join(":")
      [ review_kind, panel_id, member.presence || "member-#{vote['step_id']}" ].join(":")
    end

    def self.evidence_digest(vote)
      canonical = vote.to_h.stringify_keys.except("effective_verdict", "outcome_override_id", "original_verdict")
      Digest::SHA256.hexdigest(JSON.generate(deep_sort(canonical)))
    end

    def self.deep_sort(value)
      case value
      when Hash then value.keys.sort.to_h { |key| [ key, deep_sort(value[key]) ] }
      when Array then value.map { |item| deep_sort(item) }
      else value
      end
    end

    private

    attr_reader :workflow, :collector_step, :review_kind, :panel_id, :reviewed_head_sha, :vote

    def gate_kind = vote["verdict"] == "skipped" ? "reviewer_infrastructure" : "review"
    def gate_identity = self.class.gate_identity(review_kind:, panel_id:, vote:)
    def evidence_digest = self.class.evidence_digest(vote)

    def current_fingerprint
      WorkflowOutcomeOverrides::Fingerprint.new(
        job_id: workflow.job_id, workflow_id: workflow.id, step_id: collector_step.id,
        gate_kind:, gate_identity:, candidate_head_sha: reviewed_head_sha,
        candidate_tree_sha: nil, candidate_base_sha: nil, plan_version: nil,
        prompt_version: vote["prompt_version"].presence || review_kind,
        evidence_digest:
      )
    end
  end
end
