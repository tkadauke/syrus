module Monitors
  module Investigations
    # Records what the investigation agent reported through
    # submit_monitor_investigation: a typed verdict, the evidence it relied on
    # as references to step results and artifacts, and exactly one proposed fix.
    # The agent never makes the fix, so recording a proposal changes nothing but
    # the investigation, with two exceptions the monitor's settings decide:
    # an `inconclusive` verdict goes to the operator, and a `product_regression`
    # fix Job is filed at once when the alert policy files them automatically.
    # Everything is validated into typed Refusals; nothing reads a message.
    class Submission
      EVIDENCE_KINDS = %w[step_result artifact].freeze
      PROPOSAL_KINDS = %w[fix_job monitor_change rollback].freeze
      SUMMARY_MAX = 4000
      TITLE_MAX = 200
      DESCRIPTION_MAX = 20_000

      def initialize(rules: RuleService.new, escalation: Escalation.new, filer: FixJobFiler.new)
        @rules = rules
        @escalation = escalation
        @filer = filer
      end

      # `job_id` identifies the investigation: the Job is the agent's context.
      def call(job_id:, verdict:, summary: nil, evidence: nil, proposal: nil)
        investigation = Investigation.find_by(job_id: job_id)
        return Result.refused(Refusal.new(:investigation_unknown)) unless investigation

        result = record(investigation, verdict.to_s, summary, evidence, proposal)
        return result unless result.ok?

        follow_up(investigation.reload)
        Result.ok(investigation)
      end

      private

      def record(investigation, verdict, summary, evidence, proposal)
        investigation.with_lock do
          next Result.refused(Refusal.new(:investigation_not_started, state: investigation.state)) unless investigation.started?

          monitor = investigation.incident.monitor
          refusals = verdict_refusals(verdict) + summary_refusals(summary) +
            evidence_refusals(monitor, evidence) + proposal_refusals(monitor, verdict, proposal)
          next Result.refused(refusals) if refusals.any?

          normalized = proposal.present? ? normalize(proposal) : nil
          investigation.update!(
            state: "reported", verdict: verdict, summary: summary.to_s.strip.presence, evidence: normalized_evidence(evidence),
            proposal: normalized, decision: normalized ? "pending" : nil, reported_at: Time.current
          )
          Result.ok(investigation)
        end
      end

      def follow_up(investigation)
        return @escalation.call(investigation, "inconclusive") if investigation.verdict == "inconclusive"
        return unless file_automatically?(investigation)

        file_automatically(investigation)
      end

      def file_automatically?(investigation)
        investigation.verdict == "product_regression" && investigation.proposal_kind == "fix_job" &&
          investigation.incident.monitor.product_regression_handling == "file_automatically"
      end

      # The alert policy files the fix Job without the accept step. A Job that
      # cannot be filed leaves the proposal pending for the operator.
      def file_automatically(investigation)
        investigation.with_lock do
          next unless investigation.decision == "pending"

          filed = @filer.call(investigation)
          next unless filed.ok?

          investigation.update!(decision: "filed_automatically", fix_job: filed.value, decided_at: Time.current)
        end
      end

      def verdict_refusals(verdict)
        Investigation::VERDICTS.include?(verdict) ? [] : [ Refusal.new(:verdict_invalid, path: [ "verdict" ], allowed: Investigation::VERDICTS) ]
      end

      def summary_refusals(summary)
        return [] if summary.nil? || (summary.is_a?(String) && summary.length <= SUMMARY_MAX)

        [ Refusal.new(:summary_invalid, path: [ "summary" ], max: SUMMARY_MAX) ]
      end

      def evidence_refusals(monitor, evidence)
        return [] if evidence.nil?
        return [ Refusal.new(:evidence_not_list, path: [ "evidence" ]) ] unless evidence.is_a?(Array)

        evidence.each_with_index.filter_map do |reference, index|
          path = [ "evidence", index ]
          reference = reference.respond_to?(:to_unsafe_h) ? reference.to_unsafe_h : reference
          unless reference.is_a?(Hash) && EVIDENCE_KINDS.include?(reference["kind"].to_s) && reference["id"].is_a?(Integer)
            next Refusal.new(:evidence_reference_invalid, path: path, allowed: EVIDENCE_KINDS)
          end

          Refusal.new(:evidence_reference_unknown, path: path, kind: reference["kind"].to_s, id: reference["id"]) unless evidence_exists?(monitor, reference)
        end
      end

      def evidence_exists?(monitor, reference)
        runs = Run.where(monitor_id: monitor.id)
        results = StepResult.where(run_id: runs.select(:id))
        case reference["kind"].to_s
        when "step_result" then results.exists?(id: reference["id"])
        else Artifact.where(step_result_id: results.select(:id)).exists?(id: reference["id"])
        end
      end

      def normalized_evidence(evidence)
        Array(evidence).map { |reference| reference = reference.respond_to?(:to_unsafe_h) ? reference.to_unsafe_h : reference; { "kind" => reference["kind"].to_s, "id" => reference["id"] } }
      end

      def proposal_refusals(monitor, verdict, proposal)
        return (verdict == "inconclusive" ? [] : [ Refusal.new(:proposal_required, path: [ "proposal" ]) ]) if proposal.blank?

        proposal = hash_of(proposal)
        return [ Refusal.new(:proposal_not_object, path: [ "proposal" ]) ] unless proposal
        return [ Refusal.new(:proposal_kind_invalid, path: [ "proposal", "kind" ], allowed: PROPOSAL_KINDS) ] unless PROPOSAL_KINDS.include?(proposal["kind"].to_s)

        send("#{proposal['kind']}_refusals", monitor, proposal)
      end

      def fix_job_refusals(_monitor, proposal)
        text_refusals(proposal, "title", TITLE_MAX) + text_refusals(proposal, "description", DESCRIPTION_MAX)
      end

      def text_refusals(proposal, field, max)
        value = proposal[field]
        return [ Refusal.new(:proposal_field_missing, path: [ "proposal", field ], field: field) ] if value.to_s.strip.empty?
        return [ Refusal.new(:proposal_field_too_long, path: [ "proposal", field ], field: field, max: max) ] if value.to_s.length > max

        []
      end

      def monitor_change_refusals(monitor, proposal)
        definition = proposal["definition"]
        settings = proposal["settings"]
        return [ Refusal.new(:proposal_field_missing, path: [ "proposal", "definition" ], field: "definition") ] if definition.nil? && settings.nil?

        refusals = []
        if settings
          unknown = settings.is_a?(Hash) ? settings.keys.map(&:to_s) - RuleService::SETTING_KEYS.map(&:to_s) : [ "settings" ]
          refusals << Refusal.new(:proposal_settings_invalid, path: [ "proposal", "settings" ], allowed: RuleService::SETTING_KEYS) if unknown.any?
        end
        if definition
          validated = @rules.validate_definition(definition, target: monitor.target)
          refusals += validated.refusals unless validated.ok?
        end
        refusals
      end

      def rollback_refusals(monitor, proposal)
        id = proposal["deploy_event_id"]
        return [ Refusal.new(:proposal_field_missing, path: [ "proposal", "deploy_event_id" ], field: "deploy_event_id") ] unless id.is_a?(Integer)
        return [] if DeployEvent.exists?(id: id, target_id: monitor.target_id)

        [ Refusal.new(:proposal_deploy_unknown, path: [ "proposal", "deploy_event_id" ], id: id) ]
      end

      def hash_of(value)
        value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
        value.is_a?(Hash) ? value.deep_stringify_keys : nil
      end

      def normalize(proposal)
        proposal = hash_of(proposal)
        case proposal["kind"]
        when "fix_job" then proposal.slice("kind", "title", "description")
        when "monitor_change" then proposal.slice("kind", "definition", "settings", "reason").compact
        else
          event = DeployEvent.find(proposal["deploy_event_id"])
          { "kind" => "rollback", "deploy_event_id" => event.id, "revision" => event.new_revision, "reason" => proposal["reason"].to_s.strip.presence }.compact
        end
      end
    end
  end
end
