module Monitors
  module Investigations
    # What `submit_monitor_investigation` does: records the typed verdict, the
    # evidence it relied on and the one proposed fix on the investigation of the
    # calling Job, then follows the verdict up. An `inconclusive` verdict goes to
    # the operator as a decision; a `product_regression` fix Job is filed at once
    # only when the monitor's alert policy says so. Nothing else is applied: the
    # investigation never makes the fix.
    #
    # Everything is validated as structure (a verdict name, a reference by id, a
    # proposal kind) and refused with a typed reason; no text is read.
    class Report
      EVIDENCE_TYPES = %w[step_result artifact].freeze
      EVIDENCE_LIMIT = 50
      SUMMARY_MAX = 20_000

      def initialize(job_id:, rules: RuleService.new)
        @job_id = job_id
        @rules = rules
      end

      def call(verdict:, summary:, evidence: nil, proposal: nil)
        investigation = Investigation.for_job(@job_id)
        return Result.refused(Refusal.new(:not_a_monitor_investigation)) unless investigation

        reported = investigation.with_lock do
          record(investigation, verdict: verdict, summary: summary, evidence: evidence, proposal: proposal)
        end
        return reported unless reported.ok?

        follow_up(investigation.reload)
        Result.ok(investigation)
      end

      private

      def record(investigation, verdict:, summary:, evidence:, proposal:)
        return Result.refused(Refusal.new(:investigation_not_running, state: investigation.state)) unless investigation.running?

        found = Verdict.fetch(verdict)
        return Result.refused(Refusal.new(:verdict_unknown, path: [ "verdict" ], allowed: Verdict.names)) unless found

        text = summary.is_a?(String) ? summary.strip : ""
        return Result.refused(Refusal.new(:summary_required, path: [ "summary" ])) if text.empty? || text.length > SUMMARY_MAX

        references = resolve_evidence(investigation.incident, evidence)
        return references unless references.ok?

        proposed = parse_proposal(found, investigation.incident, proposal)
        return proposed unless proposed.ok?

        investigation.record_report!(verdict: found, summary: text, evidence: references.value, proposal: proposed.value)
        Result.ok(investigation)
      end

      # A proposal is required for a verdict with a cause to fix and refused for
      # one without.
      def parse_proposal(verdict, incident, proposal)
        if verdict.proposal_required?
          return Result.refused(Refusal.new(:proposal_required, path: [ "proposal" ])) if proposal.nil?

          Proposals.parse(proposal, incident: incident)
        else
          return Result.refused(Refusal.new(:proposal_not_allowed, path: [ "proposal" ])) unless proposal.nil?

          Result.ok(nil)
        end
      end

      # References into the incident's failing run and its repeats: a step result
      # or an artifact of those runs, by id.
      def resolve_evidence(incident, evidence)
        list = evidence.nil? ? [] : evidence
        return Result.refused(Refusal.new(:evidence_not_list, path: [ "evidence" ])) unless list.is_a?(Array) && list.size <= EVIDENCE_LIMIT

        root = incident.failing_root_run
        run_ids = [ root.id ] + Run.where(repeat_of_run_id: root.id).pluck(:id)
        refusals = []
        references = list.each_with_index.filter_map do |entry, index|
          reference = entry.is_a?(Hash) ? entry.stringify_keys : {}
          type = reference["type"].to_s
          id = reference["id"]
          path = [ "evidence", index ]
          unless EVIDENCE_TYPES.include?(type) && id.is_a?(Integer)
            refusals << Refusal.new(:evidence_reference_invalid, path: path, allowed: EVIDENCE_TYPES)
            next
          end
          unless evidence_exists?(type, id, run_ids)
            refusals << Refusal.new(:evidence_reference_unknown, path: path, type: type, id: id)
            next
          end
          { "type" => type, "id" => id }
        end
        refusals.empty? ? Result.ok(references.uniq) : Result.refused(refusals)
      end

      def evidence_exists?(type, id, run_ids)
        return StepResult.where(id: id, run_id: run_ids).exists? if type == "step_result"

        Artifact.where(id: id, step_result_id: StepResult.where(run_id: run_ids).select(:id)).exists?
      end

      def follow_up(investigation)
        verdict = Verdict.fetch(investigation.verdict)
        return Alerts.investigation_escalated(investigation) if verdict.escalates?

        proposal = investigation.proposal
        return unless proposal && verdict.files_automatically?(investigation.monitor) && Proposals.fetch(proposal["kind"]).files_automatically?

        Decision.new(rules: @rules).file_automatically(investigation)
      end
    end
  end
end
