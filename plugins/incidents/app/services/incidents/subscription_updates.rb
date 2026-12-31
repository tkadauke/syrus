module Incidents
  # Resolve subscriptions and grants at read time so revocation also removes
  # earlier entries. Both event streams are bounded after filtering.
  class SubscriptionUpdates
    LIMIT = 10

    def initialize(user, policy)
      @subscriptions = Subscription.where(user_id: user.id, incident_id: policy.scope.select(:id))
      @repositories = policy.repositories
      @mentions = Mention.where(user_id: user.id).joins(:timeline_entry).merge(TimelineEntry.where(incident_id: policy.scope.select(:id)))
    end

    def recent
      transfers = ParticipationEvent.joins(incident: :subscriptions).where(operation: "handover")
      decisions = DecisionEvent.joins(decision_request: { incident: :subscriptions })
        .merge(DecisionRequest.with_readable_target(@repositories))

      updates = entries(transfers, :operation) + entries(decisions, "incident_decision_requests.action", :outcome)
      @mentions.order(id: :desc).limit(LIMIT).preload(timeline_entry: :incident).each do |mention|
        entry = mention.timeline_entry
        updates << { display_id: entry.incident.display_id, title: SharedText.redact(entry.incident.title),
          entry_id: entry.id, action: "mention", created_at: mention.created_at }
      end
      updates.sort_by { |entry| entry[:created_at] }.reverse.first(LIMIT)
    end

    private

    def entries(events, action, *outcome)
      table = events.klass.table_name
      events.merge(@subscriptions).where("#{table}.created_at >= incident_subscriptions.created_at")
        .order(created_at: :desc, id: :desc).limit(LIMIT)
        .pluck("incidents.id", "incidents.title", "#{table}.created_at", action, *outcome)
        .map do |id, title, time, operation, result|
          { display_id: "INC-#{id}", title: SharedText.redact(title), created_at: time, action: operation, outcome: result }
        end
    end
  end
end
