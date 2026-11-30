module Steps
  # A review failure that produced no verdict is repaired by rerunning that
  # exact review. It must not reopen implementation or consume an iteration.
  module ReviewGate
    extend Base::RecoveryDeclarations
    recovery_family

    recovers_scope :run, retryable: true, with: :retry_step, automatic: true,
                   session: :fresh, target: :self, guidance: :none
    recovers :review_execution_unavailable, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none,
             copy: {
               "headline" => "Configure reviewers",
               "explanation" => "The required review panel did not meet its minimum member count."
             }
    recovers :review_evidence_mismatch, with: :restart_workflow, automatic: false,
             session: :fresh, target: :self, guidance: :none
    recovers :review_evidence_stale, with: :restart_workflow, automatic: false,
             session: :fresh, target: :self, guidance: :none
    recovers :required_review_budget_exhausted, with: :escalate, automatic: false,
             session: :fresh, target: :self, guidance: :none,
             copy: {
               "headline" => "Review budget exhausted",
               "explanation" => "The final repaired revision was not reviewed before the required review budget ran out."
             }
  end
end
