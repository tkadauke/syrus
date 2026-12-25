module Monitors
  module Investigations
    # An incident's investigation as the incidents UI reads it: the verdict, the
    # evidence and the proposal with what was decided about it. Every field is a
    # stored value; the UI branches on the states and codes, never on text.
    class View
      def self.call(incident)
        investigation = incident.investigation
        return nil unless investigation

        {
          id: investigation.id,
          state: investigation.state,
          started_by: investigation.started_by,
          job_id: investigation.job_id,
          verdict: investigation.verdict,
          summary: investigation.summary,
          evidence: investigation.evidence,
          proposal: investigation.proposal,
          proposal_state: investigation.proposal_state,
          proposal_decided_at: investigation.proposal_decided_at&.iso8601,
          proposal_decision_reason: investigation.proposal_decision_reason,
          filed_job_id: investigation.filed_job_id,
          failure_reason: investigation.failure_reason,
          needs_decision: investigation.escalated?,
          escalation_reason: investigation.escalation_reason,
          reported_at: investigation.reported_at&.iso8601
        }
      end

      # Whether an investigation can be started from the incident now.
      def self.can_start?(incident) = Starter.new.check(incident).ok?
    end
  end
end
