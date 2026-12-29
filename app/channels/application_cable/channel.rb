module ApplicationCable
  class Channel < ActionCable::Channel::Base
    before_subscribe :require_current_credentials

    def transmit(data, via: nil)
      status = connection.with_current_credentials { super }
      return if status == :delivered

      reject_stale_credentials(status)
    end

    def perform_action(data)
      return unless require_current_credentials

      super
    end

    private
      def require_current_credentials
        status = connection.credential_status
        return true if status == :current

        reject_stale_credentials(status)
        false
      end

      def reject_stale_credentials(status)
        stop_all_streams
        reject
        connection.refuse_for_credentials(status)
      end
  end
end
