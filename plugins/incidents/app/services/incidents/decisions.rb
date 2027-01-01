module Incidents
  class Decisions
    class Invalid < StandardError; end
    class Forbidden < StandardError; end
    class Conflict < StandardError; end

    def self.human!
      raise Forbidden unless Incidents.enabled?

      Syrus::Host::Current.interactive_user&.reload || raise(Forbidden)
    end

    Writer = Data.define(:user, :actor) do
      def self.for_user(user, kind)
        new(user, { actor_kind: kind, user_id: user.id })
      end

      def self.for_run(run)
        new(run.user, { user_id: run.user.id, actor_kind: "agent", run_id: run.id })
      end

      def token? = actor[:actor_kind] == "api_token"

      def check_replacement!(original)
        raise Forbidden if token? && original && !original.requester.withdrawable_by?(user)
      end
    end

    def self.writer!
      current = Syrus::Host::Current
      raise Forbidden unless Incidents.enabled? && current.delegated_repository_ids.nil?

      user = current.api_user&.reload || human!
      Writer.for_user(user, current.api_user ? "api_token" : "human")
    end

    # Trusted workflow callers supply a Run, never an acting user or an approval.
    def self.propose!(action:, proposal:, rationale:, evidence:, idempotency_key:, incident_id: nil, run: nil, agent: nil, replaces: nil, preview_revision: nil, response_revision: nil)
      raise Forbidden unless Incidents.enabled?
      raise Invalid unless proposal.is_a?(Hash) && [ rationale, evidence, idempotency_key ].all? { |s| s.is_a?(String) && s.present? && s.bytesize <= 60_000 }

      run = Syrus::Host::RunRecord.find(run.id) if run
      writer = agent || (run ? Writer.for_run(run) : writer!)
      user = writer.user
      actor = writer.actor
      attrs = { action: action, proposal: SharedText.fields(proposal.stringify_keys),
                rationale: SharedText.redact(rationale), evidence: SharedText.redact(evidence),
                idempotency_key: idempotency_key, incident_id: incident_id, replaces_id: replaces&.id }
      DecisionRequest.transaction do
        incident = lock_incidents(incident_id, attrs[:proposal]) if incident_id
        policy = DecisionPolicy.for(action).new(incident, attrs[:proposal])
        raise Invalid unless policy.requires_incident? == incident.present?
        raise Invalid unless policy.proposable? || (response_revision && agent && policy.revision_write?)
        raise Invalid if response_revision && !agent
        policy.validate_shape! unless incident
        raise Forbidden unless policy.visible?(user)
        agent&.authorize!(policy)
        if replaces
          raise Invalid unless action == "file" && replaces.action == "file"
          replaces.lock!
          raise Forbidden unless replaces.policy.visible?(user)
          agent&.find!(replaces.id)
          if replaces.decision && !DecisionRequest.exists?(replaces_id: replaces.id, idempotency_key: idempotency_key)
            raise Conflict
          end
        end
        raise Forbidden if run && !policy.workflow_scope?(run.job.repository_id)

        snapshot = nil
        request = DecisionRequest.create_or_find_by!(idempotency_key: idempotency_key) do |row|
          row.assign_attributes(attrs)
          snapshot = policy.snapshot
          if preview_revision
            raise Conflict unless action == "expand_audience" && policy.preview_revision(snapshot) == preview_revision
          end
          row.audience_preview = policy.audience_preview(snapshot)
          row.revision = revision(row, snapshot)
        end
        if request.previously_new_record?
          raise Conflict if response_revision && policy.response_revision(snapshot) != response_revision
          raise Conflict if incident&.merged_into_id
          policy.validate!
          TimelineEntry.validate_evidence!(incident, request.evidence) if response_revision
          if replaces
            DecisionEvent.create!(**actor, decision_request: replaces, outcome: "superseded", terminal: true)
          end
          DecisionEvent.create!(**actor, decision_request: request, outcome: "requested", terminal: false)
          if policy.record_immediately?(actor[:actor_kind])
            record = policy.apply!(user)
            DecisionEvent.create!(**actor, decision_request: request, outcome: "recorded", terminal: true, result_incident_id: record&.id)
            supersede!(request, actor, policy.superseded_by_recording)
          elsif incident && policy.eligible?(user)
            supersede!(request, actor, policy.replacements(DecisionRequest.where(action: action)))
          end
        elsif request.slice(*attrs.keys) != attrs.stringify_keys || request.requester.slice(*actor.keys) != actor.stringify_keys
          raise Conflict
        end
        request
      end
    end

    # Every writer holds the incident lock. A replacement never edits the
    # evidence or attribution of the request it displaces.
    def self.supersede!(request, actor, scope = DecisionRequest.all)
      pending = scope.pending.where(incident_id: request.incident_id).where.not(id: request.id)
      event = actor.merge(terminal: true, outcome: "superseded", created_at: Time.current)
      # Only the fixed supersession outcome uses bulk insertion. A duplicate
      # terminal event must roll back the whole decision.
      pending.in_batches(of: 500, load: false) do |batch|
        ids = batch.pluck(:id)
        DecisionEvent.insert_all!(ids.map { |id| event.merge(decision_request_id: id) })
      end
    end
    private_class_method :supersede!

    def self.invalidate_resolution!(request, actor)
      supersede!(request, actor, DecisionRequest.where(action: %w[resolve sign_off]))
    end

    def self.revision(request, snapshot)
      Digest::SHA256.hexdigest(JSON.generate([
        request.action, request.proposal.sort, request.rationale, request.evidence, snapshot
      ]))
    end

    # Lock both endpoints in the same order even for opposing requests.
    # Request contents are immutable, so the lookup can precede the locks.
    def self.lock_incidents(source, proposal)
      destination = proposal["canonical_id"]
      return Incident.lock.find(source) unless destination.is_a?(Integer)

      records = Incident.where(id: [ source, destination ]).order(:id).lock.index_by(&:id)
      records[source.to_i] || raise(ActiveRecord::RecordNotFound)
    end
    private_class_method :lock_incidents

    def self.decide!(id:, revision:, outcome:, reason: nil, acknowledge_restricted: false)
      raise Invalid unless %w[accepted denied withdrawn superseded].include?(outcome)
      raise Invalid unless reason.nil? || reason.is_a?(String)
      reason = SharedText.redact(reason)

      result = DecisionRequest.uncached do
        target, proposal = DecisionRequest.where(id: id).pick(:incident_id, :proposal)
        DecisionRequest.transaction do
          # Lock the shared target first so competing requests see the winning event.
          lock_incidents(target, proposal) if target
          request = DecisionRequest.lock.find(id)
          writer = outcome == "withdrawn" ? writer! : Writer.for_user(human!, "human")
          user = writer.user
          actor = writer.actor
          policy = request.policy
          raise Forbidden unless policy.visible?(user)
          raise Conflict unless request.revision == revision

          policy.lock_access!(user)
          if outcome == "withdrawn"
            raise Forbidden unless policy.visible?(user)
            raise Forbidden unless request.requester.withdrawable_by?(user)
          else
            policy.authorize!(user)
          end

          if (prior = request.decision)
            raise Conflict unless prior.user_id == user.id && prior.outcome == outcome && prior.reason == reason
            next prior
          end

          stale = policy.incident&.merged_into_id || request.revision != self.revision(request, policy.snapshot)
          if stale
            outcome = "superseded"
            reason = nil
          elsif outcome == "accepted"
            policy.validate!
            raise Invalid if policy.restricted_follow_up?(user) && acknowledge_restricted != true

            record = policy.apply!(user)
            supersede!(request, actor) if target
          end
          event = DecisionEvent.create!(decision_request: request, terminal: true, outcome: outcome,
            **actor, reason: reason, result_incident_id: record&.id)
          stale ? nil : event
        end
      end
      result || raise(Conflict)
    end
  end
end
