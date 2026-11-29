module LiveActivities
  class Delivery
    def initialize(activity, client: MobileDevices::PushDelivery.client)
      @activity = activity
      @client = client
    end

    def call
      return unless @client.configured? && @activity.ended_at.nil?

      state = State.new(@activity.job)
      event = state.terminal? ? "end" : "update"
      result = @client.deliver_live_activity(
        activity: @activity,
        payload: { aps: { timestamp: Time.current.to_i, event: event, "content-state": state.as_json,
                          "dismissal-date": (Time.current + 5.minutes).to_i } }
      )
      @activity.update!(last_state: @activity.job.state, ended_at: (Time.current if event == "end")) if result.success?
      @activity.end! if result.invalid_token?
      result
    end
  end
end
