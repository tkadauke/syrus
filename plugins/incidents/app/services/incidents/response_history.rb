module Incidents
  # Project only committed changes. A retrospective intake or a pending
  # request is never evidence of a human-confirmed end of impact.
  class ResponseHistory
    def self.events(incident)
      DecisionEvent.where(result_incident_id: incident.id).or(
        DecisionEvent.where(outcome: "recorded", decision_request_id: DecisionRequest.where(incident: incident).where.not(action: "draft_review").select(:id))
      ).where(outcome: %w[accepted recorded attached])
    end

    def self.latest_id(incident) = events(incident).maximum(:id)

    # Only the latest opening and the previous end can constrain a new time.
    def self.lower_bound(incident)
      recent = events(incident).joins(:decision_request)
        .where(incident_decision_requests: { action: %w[resolve reopen] })
        .order(id: :desc).limit(2).pluck("incident_decision_requests.proposal")
      time = recent.filter_map { |row| row["started_at"] || row["impact_ended_at"] }.first
      time ||= incident.intake&.dig("started_at")
      Time.zone.rfc3339(time) if time.present?
    end

    def initialize(incident)
      @incident = incident
      # Bind writes to the version observed before projecting the history.
      # A concurrent change can then only make the displayed revision stale.
      @policy = DecisionPolicy.new(incident, {})
      @snapshot = @policy.snapshot
      _, _, @state, latest, @audience = @snapshot
      @intervals = incident.planned? ? [] : [ { started_at: incident.intake&.fetch("started_at", nil).presence } ]
      @fields = {}
      @peak = incident.level
      @version = 0
      return unless latest

      self.class.events(incident).preload(:decision_request).find_each(finish: latest, batch_size: 100) do |event|
        row = event.decision_request
        @version += 1
        @peak = [ @peak, row.audience_preview&.dig("previous_level"), row.proposal["level"] ].compact.min
        @fields.merge!(row.proposal.slice(*DecisionPolicy::Update::FIELDS, "intervention", "outcome", "verification", "risks"))
        @fields["evidence"] = row.evidence
        self.class.advance(@intervals, row)
        if row.action == "reopen"
          @fields.except!("verification", "risks", "intervention", "next_update")
        end
      end
    end

    # A later intervention cannot supply a missing first mitigation time.
    def self.advance(intervals, row)
      if row.action == "mitigate" && !intervals.last.key?(:mitigated_at)
        intervals.last[:mitigated_at] = row.proposal["mitigated_at"]
      end
      intervals.last[:impact_ended_at] = row.proposal.fetch("impact_ended_at") if row.action == "resolve"
      if row.action == "reopen"
        intervals << { started_at: row.proposal["started_at"] }
        intervals.last[:detected_at] = row.proposal["detected_at"] if row.proposal.key?("detected_at")
      end
    end

    def payload
      periods = @intervals.map { |period| period[:mitigated_at] ? period : period.except(:mitigated_at) }
      { version: @version, fields: SharedText.fields(@fields), peak_level: @peak, intervals: periods, state: @state,
        revision: @policy.response_revision(@snapshot), readers: @audience.last.size,
        lead_user_id: @incident.lead_user_id, lead_coworker_id: @incident.lead_coworker_id }
    end
  end
end
