module Incidents
  class Filing
    attr_reader :draft, :user, :policy

    def initialize(proposal:, rationale:, evidence:)
      @user = Decisions.human!
      raise Decisions::Invalid unless [ rationale, evidence ].all? { |text| text.is_a?(String) && text.present? && text.bytesize <= 60_000 }

      @draft = DecisionRequest.new(action: "file", proposal: proposal, rationale: rationale, evidence: evidence)
      @policy = draft.policy
      policy.validate_shape!
      policy.authorize!(user)
      policy.validate!
    end

    def preview
      snapshot = policy.snapshot
      { revision: Decisions.revision(draft, snapshot), audience: policy.audience_preview(snapshot),
        matches: self.class.matches(user, policy.repository_ids, draft.proposal.fetch("title")) }
    end

    def file!(revision:, key:, replaces_id: nil, replaces_revision: nil)
      raise Decisions::Invalid unless key.is_a?(String) && key.present?

      DecisionRequest.transaction do
        original = DecisionRequest.lock.find_by!(id: replaces_id, action: "file") if replaces_id
        raise Decisions::Conflict if original && original.revision != replaces_revision

        row = Decisions.propose!(action: "file", proposal: draft.proposal, rationale: draft.rationale,
          evidence: draft.evidence, idempotency_key: Digest::SHA256.hexdigest([ user.id, key ].to_json), replaces: original)
        Decisions.decide!(id: row.id, revision: revision, outcome: "accepted")
      end
    end

    def self.leads(ids)
      direct = Syrus::Host::RepositoryMembershipRecord.where(repository_id: ids).pluck(:user_id, :repository_id)
      teams = Syrus::Host::TeamRepositoryRecord.where(repository_id: ids).pluck(:team_id, :repository_id).group_by(&:first)
      inherited = Syrus::Host::TeamMembershipRecord.where(team_id: teams.keys).pluck(:user_id, :team_id).flat_map do |user_id, team_id|
        teams.fetch(team_id).map { |_, repo_id| [ user_id, repo_id ] }
      end
      grants = (direct | inherited).group_by(&:first)
      Syrus::Host::UserRecord.where(id: grants.keys).order(:name, :id).pluck(:id, :name).map do |id, name|
        { id: id, name: name, repository_ids: grants.fetch(id).map(&:last) }
      end
    end

    def self.matches(user, ids, title)
      links = IncidentRepository.where(repository_id: ids)
      candidates = Policy.new(user).scope.where(id: links.select(:incident_id)).where.not(level: "L4")
      words = title.downcase.scan(/[[:alnum:]]+/).uniq
      latest = DecisionEvent.where(outcome: "accepted").where.not(result_incident_id: nil)
        .group(:result_incident_id).select("MAX(incident_decision_events.id)")
      inactive = DecisionEvent.where(id: latest).joins(:decision_request)
        .where(incident_decision_requests: { action: %w[resolve sign_off] }).select(:result_incident_id)
      candidates.where.not(id: inactive).order(id: :desc).limit(100).to_a
        .sort_by { |record| -(words & record.title.downcase.scan(/[[:alnum:]]+/)).size }
        .first(5).map { |record| record.slice(:title, :level).merge(display_id: record.display_id, web_path: record.web_path) }
    end
  end
end
