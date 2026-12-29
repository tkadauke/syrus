module Monitors
  # An investigation as the incident shows it: the typed verdict, the evidence
  # references, the one proposed fix and what was decided, with the Job it ran
  # as and the fix Job it filed. Every field is a stored value; nothing is read
  # from a message.
  class InvestigationView
    def self.call(investigation)
      return nil unless investigation

      {
        id: investigation.id,
        failure_id: investigation.failure_id,
        incident_id: investigation.incident_id,
        state: investigation.state,
        started_by: investigation.started_by,
        job_id: investigation.job_id,
        verdict: investigation.verdict,
        summary: investigation.summary,
        evidence: Array(investigation.evidence),
        proposal: investigation.proposal,
        decision: investigation.decision,
        decided_at: investigation.decided_at&.iso8601,
        fix_job_id: investigation.fix_job_id,
        escalation_reason: investigation.escalation_reason,
        needs_decision: investigation.escalated? && !investigation.incident.acknowledged?,
        failure_code: investigation.failure_code,
        reported_at: investigation.reported_at&.iso8601,
        can_decide: investigation.reported? && investigation.decision == "pending"
      }
    end

    # Whether an investigation can be started for the incident now.
    def self.startable?(incident)
      incident.open? && incident.investigation.nil? && !incident.monitor.target.repository_id.nil?
    end
  end
end
