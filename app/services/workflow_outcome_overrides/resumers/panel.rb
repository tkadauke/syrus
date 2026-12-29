module WorkflowOutcomeOverrides
  module Resumers
    class Panel < Review
      def call = reconcile_active_loop!

      private

      def apply_evidence(entries, source, _review_kind)
        ReviewGate.new(workflow, source).consume!(override)
        index = matching_aggregate_index(entries, source)
        entries[index] = entries.fetch(index).merge(
          "effective_verdict" => "approved", "outcome_override_id" => override.id
        )
        "approved"
      end
    end
  end
end
