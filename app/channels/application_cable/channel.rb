module ApplicationCable
  class Channel < ActionCable::Channel::Base
    before_subscribe :require_current_credentials

    def transmit(data, via: nil)
      accepted = connection.with_current_credentials { super }
      return if accepted

      reject_stale_credentials
    end

    def perform_action(data)
      return unless require_current_credentials

      super
    end

    private
      def require_current_credentials
        return true if connection.credentials_current?

        reject_stale_credentials
        false
      end

      def reject_stale_credentials
        stop_all_streams
        reject
        connection.close(reason: "unauthorized", reconnect: false)
      end
  end
end
