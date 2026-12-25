module Monitors
  module Investigations
    # What the operator does with an investigation's proposed fix. Accepting
    # does the one thing the proposal names, and only that:
    #
    # - a fix Job is filed on the repository linked to the incident's target;
    # - a monitor change is saved through the rule service, so a change that
    #   loosens a check is still held for approval and a definition still needs
    #   its dry run;
    # - a rollback only records the decision and tells the operator, who performs
    #   it. Syrus never rolls a deploy back.
    #
    # A proposal is decided once. An acceptance the rule service refuses leaves
    # the proposal pending, with the typed refusals, so nothing is half done.
    class Decision
      def initialize(rules: RuleService.new, filer: FixJobFiler.new)
        @rules = rules
        @filer = filer
      end

      def accept(investigation, actor:)
        decide(investigation) do
          case investigation.proposal_kind
          when "fix_job" then accept_fix_job(investigation, actor)
          when "monitor_change" then accept_monitor_change(investigation, actor)
          else accept_rollback(investigation, actor)
          end
        end
      end

      def reject(investigation, actor:)
        decide(investigation) do
          investigation.update!(decision: "rejected", decided_by_id: actor_id(actor), decided_at: Time.current)
          Result.ok(investigation)
        end
      end

      private

      def decide(investigation)
        investigation.with_lock do
          next Result.refused(Refusal.new(:investigation_not_reported, state: investigation.state)) unless investigation.reported?
          next Result.refused(Refusal.new(:proposal_missing)) if investigation.proposal.blank?
          next Result.refused(Refusal.new(:proposal_already_decided, decision: investigation.decision.to_s)) unless investigation.decision == "pending"

          yield
        end
      end

      def accept_fix_job(investigation, actor)
        filed = @filer.call(investigation, actor: actor)
        return filed unless filed.ok?

        investigation.update!(decision: "accepted", fix_job: filed.value, decided_by_id: actor_id(actor), decided_at: Time.current)
        Result.ok(investigation)
      end

      def accept_monitor_change(investigation, actor)
        proposal = investigation.proposal
        saved = @rules.update_monitor(
          investigation.incident.monitor, definition: proposal["definition"], settings: (proposal["settings"] || {}).symbolize_keys, actor: actor
        )
        return saved unless saved.ok?

        investigation.update!(decision: "accepted", decided_by_id: actor_id(actor), decided_at: Time.current)
        Result.ok(investigation)
      end

      def accept_rollback(investigation, actor)
        investigation.update!(decision: "accepted", decided_by_id: actor_id(actor), decided_at: Time.current)
        Alerts.rollback_accepted(investigation)
        Result.ok(investigation)
      end

      def actor_id(actor) = actor.respond_to?(:id) ? actor.id : actor
    end
  end
end
