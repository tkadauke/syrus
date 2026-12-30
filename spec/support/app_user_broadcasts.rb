module AppUserBroadcasts
  def user_broadcasts(user)
    stream = AppUserChannel.broadcasting_for(user)
    events = []
    subscriber = lambda do |*, payload|
      events << payload.fetch(:message).as_json if payload[:broadcasting] == stream
    end
    ActiveSupport::Notifications.subscribed(subscriber, "broadcast.action_cable") { yield }
    events
  end
end
