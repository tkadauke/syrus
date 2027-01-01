module Incidents
  # Only the reviewed excerpt belongs in the target's history. The source
  # proposal can have a different audience and stays in the filing inbox.
  class EvidenceAttachment
    def initialize(reference:, evidence:, replaces_id: nil, replaces_revision: nil)
      writer = Decisions.writer!
      @user = writer.user
      @actor = writer.actor
      raise Decisions::Invalid unless evidence.is_a?(String) && evidence.present? && evidence.bytesize <= 60_000

      raise Decisions::Invalid unless replaces_id.nil? || replaces_id.is_a?(Integer)

      @incident = Policy.new(@user).find!(reference)
      @original = DecisionRequest.find_by!(id: replaces_id, action: "file") if replaces_id
      @original&.policy&.authorize!(@user)
      writer.check_replacement!(@original)
      raise Decisions::Conflict if @original && @original.revision != replaces_revision

      @draft = DecisionRequest.new(action: "attach_evidence", incident: @incident, replaces_id: @original&.id,
        proposal: {}, evidence: SharedText.redact(evidence), rationale: @incident.display_id)
      @policy = @draft.policy
      @policy.authorize!(@user)
    end

    def preview
      raise Decisions::Conflict if @incident.merged_into_id || @original&.decision || @incident.planned? || !%w[active mitigated].include?(@incident.decision_state)

      snapshot = @policy.snapshot
      { revision: Decisions.revision(@draft, [ @original&.id, @original&.revision, snapshot ]),
        readers: snapshot.last.last.size, title: SharedText.redact(@incident.title), display_id: @incident.display_id }
    end

    def attach!(revision:, key:)
      raise Decisions::Invalid unless key.is_a?(String) && key.present?

      DecisionRequest.transaction do
        @incident.lock!
        @original&.lock!
        @policy.lock_access!(@user, additional_ids: @original&.policy&.repository_ids || [])
        @original&.policy&.authorize!(@user)
        @policy.authorize!(@user)
        @draft.idempotency_key = Digest::SHA256.hexdigest([ @user.id, key ].to_json)
        if (prior = DecisionRequest.find_by(idempotency_key: @draft.idempotency_key))
          raise Decisions::Conflict unless prior.action == @draft.action && prior.incident_id == @incident.id &&
            prior.replaces_id == @draft.replaces_id && prior.evidence == @draft.evidence && prior.revision == revision &&
            prior.decision&.outcome == "attached" && prior.decision.user_id == @user.id
          next prior.decision
        end

        confirmation = preview
        raise Decisions::Conflict unless revision == confirmation.fetch(:revision)

        @draft.revision = revision
        @draft.audience_preview = { readers: confirmation.fetch(:readers) }
        @draft.save!
        DecisionEvent.create!(**@actor, decision_request: @original, terminal: true, outcome: "superseded") if @original
        DecisionEvent.create!(**@actor, decision_request: @draft, terminal: false, outcome: "requested")
        Decisions.invalidate_resolution!(@draft, @actor)
        DecisionEvent.create!(**@actor, decision_request: @draft, terminal: true, outcome: "attached", result_incident_id: @incident.id)
      end
    end
  end
end
