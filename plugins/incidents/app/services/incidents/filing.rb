module Incidents
  class Filing
    attr_reader :draft, :user, :policy

    def initialize(proposal:, rationale:, evidence:, source: nil)
      @user = Decisions.human!
      raise Decisions::Invalid unless [ rationale, evidence ].all? { |text| text.is_a?(String) && text.present? && text.bytesize <= 60_000 }

      @draft = DecisionRequest.new(action: "file", proposal: SharedText.fields(proposal),
        rationale: SharedText.redact(rationale), evidence: SharedText.redact(evidence))
      @policy = draft.policy
      policy.validate_shape!
      policy.authorize!(user)
      policy.validate!
      @source = intake_link(source) if source
    end

    def preview
      snapshot = policy.snapshot
      { revision: preview_revision(Decisions.revision(draft, snapshot)), audience: policy.audience_preview(snapshot),
        matches: self.class.matches(user, policy.repository_ids, draft.proposal.fetch("title")) }
    end

    def file!(revision:, key:, replaces_id: nil, replaces_revision: nil)
      raise Decisions::Invalid unless key.is_a?(String) && key.present?

      DecisionRequest.transaction do
        original = DecisionRequest.lock.find_by!(id: replaces_id, action: "file") if replaces_id
        raise Decisions::Conflict if original && original.revision != replaces_revision

        row = Decisions.propose!(action: "file", proposal: draft.proposal, rationale: draft.rationale,
          evidence: draft.evidence, idempotency_key: Digest::SHA256.hexdigest([ user.id, key ].to_json), replaces: original)
        raise Decisions::Conflict unless preview_revision(row.revision) == revision

        event = Decisions.decide!(id: row.id, revision: row.revision, outcome: "accepted")
        # Replaying a filing must never restore a subsequently removed link.
        Work.new(event.result_incident_id).link(**@source) if @source && event.previously_new_record?
        event
      end
    end

    def preview_revision(revision)
      @source ? Digest::SHA256.hexdigest([ revision, @source ].to_json) : revision
    end

    def intake_link(source)
      type, ref = source.values_at("from", "ref")
      target = WorkTargets.new(user, Policy.new(user)).resolve(type, ref) || raise(ActiveRecord::RecordNotFound)
      relation = { "job" => "evidence", "failure" => "detected",
        "incident" => target[:level] == "L4" ? "occurred_during" : "recurred_from" }.fetch(type) { raise Decisions::Invalid }
      if type == "incident"
        raise Decisions::Invalid if source["relation"] != relation || draft.proposal["level"] == "L4"
      end
      { target_type: type, target_ref: ref, relationship: relation }
    end
    private :intake_link, :preview_revision

    def self.leads(ids)
      grants = DecisionPolicy.reader_grants(ids)
      Syrus::Host::UserRecord.where(id: grants.keys).order(:name, :id).pluck(:id, :name).map do |id, name|
        { id: id, name: name, repository_ids: grants.fetch(id) }
      end
    end

    def self.matches(user, ids, title, excluding: nil)
      links = IncidentRepository.where(repository_id: ids)
      candidates = Policy.new(user).scope.canonical.where(id: links.select(:incident_id)).where.not(level: "L4")
      candidates = candidates.where.not(id: excluding) if excluding
      words = title.downcase.scan(/[[:alnum:]]+/).uniq
      latest = DecisionEvent.where(outcome: "accepted").where.not(result_incident_id: nil)
        .group(:result_incident_id).select("MAX(incident_decision_events.id)")
      inactive = DecisionEvent.where(id: latest).joins(:decision_request)
        .where(incident_decision_requests: { action: %w[resolve sign_off] }).select(:result_incident_id)
      candidates.where.not(id: inactive).order(id: :desc).limit(100).to_a
        .sort_by { |record| -(words & record.title.downcase.scan(/[[:alnum:]]+/)).size }
        .first(5).map { |record| SharedText.fields(record.slice(:title, :level)).merge(display_id: record.display_id, web_path: record.web_path) }
    end
  end
end
