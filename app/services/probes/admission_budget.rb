module Probes
  # The workflow admission budget would admit the Workflow now.
  class AdmissionBudget < Base
    probe_name :admission_budget

    def call(workflow:, **)
      decision = WorkflowAdmissionBudget.call(workflow: workflow)
      return passed(evidence: { action: decision.action }) if decision.admit?

      failed(:admission_budget_exhausted, evidence: decision.artifact, retry_at: decision.delay_until)
    end
  end
end
