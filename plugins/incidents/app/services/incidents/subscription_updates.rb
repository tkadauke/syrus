module Incidents
  # Resolve subscriptions and grants at read time so revocation also removes
  # earlier entries. Both event streams are bounded after filtering.
  class SubscriptionUpdates
    LIMIT = 10

    def initialize(user, policy)
      @subscriptions = Subscription.where(user_id: user.id, incident_id: policy.scope.select(:id))
      @repositories = policy.repositories
    end

    def recent
      transfers = ParticipationEvent.joins(incident: :subscriptions).where(operation: "handover")
      decisions = DecisionEvent.joins(decision_request: { incident: :subscriptions })
        .merge(DecisionRequest.with_readable_target(@repositories))

      updates = entries(transfers, :operation) + entries(decisions, "incident_decision_requests.action", :outcome)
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
