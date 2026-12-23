module RuntimeRelay
  # The relay's single channel. Frames travel as `{ "f" => <protocol json> }`
  # so the protocol layer validates the exact bytes the peer sent.
  #
  # No threads: Action Cable's own timer and the wake-up broadcast both call
  # Link#pump, which is idempotent (calls are claimed with a compare-and-set).
  class Channel < ActionCable::Channel::Base
    periodically every: 1.second do
      @link&.pump
    end

    def subscribed
      @link = Hub::Link.new(
        authorized_key: connection.relay_worker_key,
        transmit: ->(json) { transmit({ "f" => json }) },
        closer: ->(reason) { connection.close(reason: reason, reconnect: false) }
      )
      stream_from(Hub.wake_stream(connection.relay_worker_key)) { |_message| @link.pump }
    end

    def receive(data)
      @link.receive(data["f"])
    end

    def unsubscribed
      @link&.disconnected!
    end
  end
end
