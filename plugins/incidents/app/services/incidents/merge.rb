module Incidents
  # Keep the decision on the source. A result_incident_id would project its
  # evidence and lifecycle into the destination's response history.
  class Merge < DecisionPolicy
    def self.response_proposal(proposal, scope)
      raise Decisions::Invalid unless proposal.is_a?(Hash) && proposal.stringify_keys.keys == [ "canonical" ]

      { canonical_id: scope.find!(proposal.stringify_keys.fetch("canonical")).id }
    end

    def target_id = proposal["canonical_id"]

    def replacements(scope)
      scope.where("json_extract(incident_decision_requests.proposal, '$.canonical_id') = ?", target_id)
    end

    def visible?(user)
      super && target_id.is_a?(Integer) && Policy.new(user).scope.exists?(id: target_id)
    end

    def eligible?(user)
      super && Responder.exists?(incident_id: target_id, user_id: user.id)
    end

    def authorize!(user)
      super
      raise Decisions::Forbidden unless Responder.where(incident_id: target_id, user_id: user.id).lock.first
    end

    def workflow_scope?(repository_id) = super && destination.repository_ids.include?(repository_id)
    def access_repository_ids = repository_ids | destination.repository_ids

    def snapshot
      entries = TimelineEntry.where(incident_id: [ incident.id, target_id ])
      edits = TimelineChange.where(timeline_entry_id: entries.select(:id))
      [ super, destination.snapshot, target.merged_into_id, entries.maximum(:id), edits.maximum(:id) ]
    end

    def response_revision(version = snapshot) = super(version.first)

    def validate!
      raise Decisions::Invalid unless proposal.keys == [ "canonical_id" ] && target_id != incident.id
      raise Decisions::Invalid unless incident.planned? == target.planned?
      raise Decisions::Conflict if incident.merged_into_id || target.merged_into_id
    end

    def audience_preview(version)
      source, canonical = version
      { "canonical" => target.display_id,
        "source_readers" => source.last.last.size, "canonical_readers" => canonical.last.last.size,
        "different_audience" => source.last != canonical.last }
    end

    def apply!(_user)
      incident.update!(merged_into_id: target_id)
      nil
    end

    private

    def target = @target ||= Incident.find(target_id)
    def destination = @destination ||= DecisionPolicy.new(target, {})
  end
end
