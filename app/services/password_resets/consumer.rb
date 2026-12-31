module PasswordResets
  class Consumer
    Result = Data.define(:user, :success) do
      def success? = success
    end

    def self.call(token:, password_params:)
      user = User.find_by_password_reset_token!(token)
      success = false

      user.with_lock do
        # Resolving again while holding the user row lock makes consumption
        # atomic: another successful reset changes password_digest, which
        # invalidates every token issued for the previous digest.
        current_user = User.find_by_password_reset_token!(token)
        raise ActiveSupport::MessageVerifier::InvalidSignature unless current_user.id == user.id

        next unless password_params[:password].present? && user.update(password_params)

        user.sessions.destroy_all
        user.revoke_api_token!
        user.user_api_tokens.delete_all
        success = true
      end

      disconnect(user) if success
      Result.new(user:, success:)
    end

    def self.disconnect(user)
      ActionCable.server.remote_connections.where(current_user: user).disconnect(reconnect: false)
      true
    rescue StandardError => error
      Rails.logger.warn("Password reset remote disconnect failed: #{error.class}: #{error.message}")
      false
    end
    private_class_method :disconnect
  end
end
