module ApplicationCable
  class Channel < ActionCable::Channel::Base
    before_subscribe :require_current_credentials

    def transmit(data, via: nil)
      return unless require_current_credentials

      super
    end

    def perform_action(data)
      return unless require_current_credentials

      super
    end

    private
      def require_current_credentials
        return true if connection.credentials_current?

        stop_all_streams
        reject
        connection.close(reason: "unauthorized", reconnect: false)
        false
      end
  end
end
