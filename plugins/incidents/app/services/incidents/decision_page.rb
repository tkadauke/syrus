module Incidents
  class DecisionPage
    PER_PAGE = 25
    attr_reader :rows, :next_before

    # Restrict the action picker and its dedicated page before either cursor.
    def self.reviewable(user, repositories)
      responding = Responder.where(user_id: user.id).select(:incident_id)
      writable = Syrus::Host::RepositoryRecord.writable_by(user).select(:id)
      DecisionRequest.pending.with_readable_target(repositories).where(incident_id: responding)
        .where("json_extract(proposal, '$.canonical_id') IS NULL OR json_extract(proposal, '$.canonical_id') IN (?)", responding)
        .where("json_extract(proposal, '$.repository_id') IS NULL OR json_extract(proposal, '$.repository_id') IN (?)", writable)
    end

    def initialize(user, incident:, before:, history:, pending: false, reviewable: false)
      @user = user
      @incident = incident
      scope = if incident && reviewable
        self.class.reviewable(user, readable).where(incident: incident)
      elsif incident
        pending ? incident_requests.pending : incident_requests
      else
        filings(history)
      end
      scope = scope.where("incident_decision_requests.id < ?", before.to_i) if before.to_s.match?(/\A\d{1,18}\z/)
      @rows = scope.order(id: :desc).limit(PER_PAGE + 1).preload(:requester, :decision).to_a
      if rows.size > PER_PAGE
        rows.pop
        @next_before = rows.last.id
      end
      @attachments = history && !incident ? visible_attachments : {}
      @eligibility = Eligibility.new(user, incident && Responder.exists?(incident: incident, user_id: user.id), rows)
    end

    class Eligibility
      def initialize(user, responder, rows)
        @responder = responder
        destinations = rows.filter_map { |row| row.proposal["canonical_id"] }
        @responding_to = Responder.where(user_id: user.id, incident_id: destinations).pluck(:incident_id).to_set
        targets = rows.filter_map { |row| row.proposal["repository_id"] }
        @writable = Syrus::Host::RepositoryRecord.writable_by(user).where(id: targets).pluck(:id).to_set
      end

      def eligible?(row)
        return true unless row.incident_id

        return @responder && @responding_to.include?(row.proposal["canonical_id"]) if row.proposal["canonical_id"]

        target = row.proposal["repository_id"]
        @responder && (!target || @writable.include?(target))
      end
    end

    def eligible?(row) = @eligibility.eligible?(row)

    def decision_for(row)
      @attachments.fetch(row.id) { row.decision }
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

    # Keep the proposal's requester, evidence and cursor. Only the outcome
    # comes from the attachment, subject to current access to its target.
    def visible_attachments
      ids = rows.filter_map { |row| row.id if row.decision&.outcome == "superseded" }
      return {} if ids.empty?

      DecisionEvent.joins(:decision_request)
        .where(outcome: "attached", result_incident_id: Policy.new(@user).scope.select(:id))
        .where(incident_decision_requests: { replaces_id: ids, action: "attach_evidence" })
        .select("incident_decision_events.*, incident_decision_requests.replaces_id AS source_id")
        .index_by(&:source_id)
    end

    def incident_requests
      filed = DecisionEvent.where(result_incident_id: @incident.id).select(:decision_request_id)
      filing = visible_filings(DecisionRequest.where(incident_id: nil, id: filed))
      related = DecisionRequest.where(incident_id: @incident.id).with_readable_target(readable)
      related.or(filing)
    end
  end
end
