module WhiteboardEvents
  # Observe the wire payload on this user's channel, including real serialization.
  def whiteboard_events(chat, field = "whiteboard")
    stream = AppUserChannel.broadcasting_for(chat.user)
    broadcasts = ActionCable.server.pubsub.broadcasts(stream)
    offset = broadcasts.length
    yield
    broadcasts.drop(offset).map { |message| JSON.parse(message) }.select do |event|
      event["resource"] == "chat" && event["id"] == chat.id && Array(event["changed"]).include?(field)
    end
  end
end
