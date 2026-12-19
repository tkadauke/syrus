module Steps
  class ReviewPanelCollect < Base
    include ReviewGate
    def call
      details = step.details.to_h
      review_kind = details.fetch("panel_review_kind")
      artifact_key = Step::Kind.fetch(review_kind).review_gate.fetch(:artifact_key)
      result = ReviewEvidence::ArtifactUpdate.call!(workflow:, artifact_key:) do |entries|
        submitted_votes = entries.select do |entry|
          entry["panel_id"] == details["panel_id"] && entry["iteration"].to_i == step.iteration && !entry["aggregate"]
        end
        votes = submitted_votes.map do |vote|
          WorkflowOutcomeOverrides::ReviewVerdict.apply!(
            workflow:, collector_step: step, review_kind:, panel_id: details["panel_id"],
            reviewed_head_sha: details["reviewed_head_sha"], vote:
          )
        end
        consensus = ProviderRouting::PanelConsensus.call(
          member_verdicts: votes.map { |vote| vote.merge("verdict" => vote["effective_verdict"] || vote["verdict"]) },
          consensus: details.fetch("consensus"),
          min_members: details.fetch("min_members")
        )
        entries << {
          "iteration" => step.iteration,
          "panel_id" => details["panel_id"],
          "aggregate" => true,
          "reviewed_head_sha" => details["reviewed_head_sha"],
          "verdict" => consensus.verdict,
          "vote_breakdown" => consensus.breakdown,
          "votes" => votes.map { |vote| vote.slice("provider", "model", "verdict", "effective_verdict", "original_verdict", "outcome_override_id") },
          "consensus" => details["consensus"],
          "dropped_members" => details["dropped_members"],
          "non_blocking_findings" => consensus.verdict == "approved" ? votes.select { |vote| vote["verdict"] == "needs_work" }.map { |vote| vote.slice("provider", "model", "critique") } : []
        }
        consensus
      end
      if result.verdict == "skipped" && details["required"]
        fail_with!(:review_execution_unavailable, "required #{review_kind} panel did not meet its minimum member count")
      end
    end
  end
end
