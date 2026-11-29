module LiveActivities
  class Delivery
    def initialize(client: Apns::Client.new, clock: -> { Time.current })
      @client = client
      @clock = clock
    end

    def call(activity)
      return activity.end! if activity.expires_at <= @clock.call

      state = State.for(activity.job)
      payload = {
        aps: {
          timestamp: @clock.call.to_i,
          event: state.terminal? ? "end" : "update",
          "content-state": {
            phase: state.phase,
            outcome: state.outcome,
            "started-at": activity.started_at.to_i
          },
          "dismissal-date": state.terminal? ? (@clock.call + 1.hour).to_i : nil
        }.compact
      }
      result = @client.deliver_live_activity(activity: activity, payload: payload)
      if result.success?
        activity.update!(last_state: activity.job.state, ended_at: (state.terminal? ? @clock.call : nil))
      elsif result.invalid_token?
        activity.end!
      end
      result
    end
  end
end
