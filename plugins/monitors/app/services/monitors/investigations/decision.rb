module Monitors
  module Investigations
    # An operator's decision about an investigation's proposed fix, and the
    # automatic filing the monitor's alert policy may do instead. Accepting
    # carries the proposal out through its kind: a fix Job is filed on the
    # repository linked to the target, a monitor change is saved through the rule
    # service (a change that loosens a check is still held for approval), and a
    # rollback is recorded and sent to the operator, who performs it. A proposal
    # is decided once; a refused acceptance leaves it pending.
    class Decision
      def initialize(rules: RuleService.new)
        @rules = rules
      end

      # Whether the proposal could be accepted now, without accepting it.
      def check(investigation)
        pending = pending_refusal(investigation)
        pending ? Result.refused(pending) : Result.ok(investigation)
      end

      def accept(investigation, actor:)
        decide(investigation) do
          carried = handler(investigation).accept(investigation, investigation.proposal, actor: actor, rules: @rules)
          next carried unless carried.ok?

          investigation.decide_proposal!("accepted", actor_id: actor&.id, filed_job_id: carried.value[:filed_job_id])
          Result.ok(carried.value)
        end
      end

      def reject(investigation, actor:, reason: nil)
        decide(investigation) do
          investigation.decide_proposal!("rejected", actor_id: actor&.id, reason: reason)
          Result.ok({})
        end
      end

      # The monitor's alert policy files a `product_regression` fix Job without
      # the accept step. It is the same filing an accept does, recorded as
      # automatic.
      def file_automatically(investigation)
        decide(investigation) do
          carried = handler(investigation).accept(investigation, investigation.proposal, actor: nil, rules: @rules)
          next carried unless carried.ok?

          investigation.decide_proposal!("filed_automatically", filed_job_id: carried.value[:filed_job_id])
          Result.ok(carried.value)
        end
      end

      private

      def decide(investigation)
        investigation.with_lock do
          refusal = pending_refusal(investigation)
          next Result.refused(refusal) if refusal

          yield
        end
      end

      def pending_refusal(investigation)
        return Refusal.new(:proposal_missing) if investigation.proposal.nil?
        return Refusal.new(:proposal_already_decided, state: investigation.proposal_state) unless investigation.proposal_pending?

        nil
      end

      def handler(investigation) = Proposals.fetch(investigation.proposal.fetch("kind"))
    end
  end
end
