module Incidents
  class DecisionPage
    PER_PAGE = 25
    attr_reader :rows, :next_before

    def initialize(user, incident:, before:, history:)
      @user = user
      @incident = incident
      scope = incident ? incident_requests : filings(history)
      scope = scope.where("incident_decision_requests.id < ?", before.to_i) if before.to_s.match?(/\A\d{1,18}\z/)
      @rows = scope.order(id: :desc).limit(PER_PAGE + 1).preload(:requester, :decision).to_a
      if rows.size > PER_PAGE
        rows.pop
        @next_before = rows.last.id
      end
      @responder = incident && Responder.exists?(incident: incident, user_id: user.id)
      targets = rows.filter_map { |row| row.proposal["repository_id"] }
      @writable = writable.where(id: targets).pluck(:id).to_set
    end

    def eligible?(row)
      return true unless row.incident_id

      target = row.proposal["repository_id"]
      @responder && (!target || @writable.include?(target))
    end

    private

    def readable = Policy.new(@user).repositories
    def writable = Syrus::Host::RepositoryRecord.writable_by(@user)

    # Filter before applying the cursor limit so inaccessible requests neither
    # consume page slots nor leak through the continuation cursor.
    def filings(history)
      scope = DecisionRequest.where(incident_id: nil)
      scope = history ? scope.where.associated(:decision) : scope.pending
      visible_filings(scope)
    end

    def visible_filings(scope)
      entries = if DecisionRequest.connection.adapter_name == "SQLite"
        "json_each(incident_decision_requests.proposal, '$.repository_ids') AS refs"
      else
        "JSON_TABLE(incident_decision_requests.proposal, '$.repository_ids[*]' COLUMNS (value BIGINT PATH '$')) AS refs"
      end
      allowed = readable.where(id: writable.select(:id)).select(:id)
      scope.where("NOT EXISTS (SELECT 1 FROM #{entries} WHERE refs.value NOT IN (?))", allowed)
    end

    def incident_requests
      filed = DecisionEvent.where(result_incident_id: @incident.id).select(:decision_request_id)
      filing = visible_filings(DecisionRequest.where(incident_id: nil, id: filed))
      target = "json_extract(incident_decision_requests.proposal, '$.repository_id')"
      related = DecisionRequest.where(incident_id: @incident.id)
        .where("#{target} IS NULL OR #{target} IN (?)", readable.select(:id))
      related.or(filing)
    end
  end
end
