module Authentication
  extend ActiveSupport::Concern

  SUDO_MODE_WINDOW = 10.minutes

  included do
    before_action :require_authentication
    helper_method :authenticated?
  end

  class_methods do
    def allow_unauthenticated_access(**options)
      skip_before_action :require_authentication, **options
    end
  end

  private
    def authenticated?
      resume_session
    end

    def require_authentication
      resume_session || request_authentication
    end

    def resume_session
      Current.session ||= find_session_by_cookie
    end

    def find_session_by_cookie
      Session.find_by(id: cookies.signed[:session_id]) if cookies.signed[:session_id]
    end

    def request_authentication
      session[:return_to_after_authenticating] = request.url
      if User.count.zero?
        redirect_to new_user_path, notice: "Create the first account — it will be the admin."
      else
        redirect_to new_session_path
      end
    end

    def after_authentication_url
      after_authentication_redirect(default: root_url, onboarding: onboarding_url)
    end

    def after_authentication_path
      after_authentication_redirect(default: root_path, onboarding: onboarding_path)
    end

    def start_new_session_for(user)
      user.sessions.create!(user_agent: request.user_agent, ip_address: request.remote_ip).tap do |session|
        Current.session = session
        cookies.signed.permanent[:session_id] = { value: session.id, httponly: true, same_site: :lax }
        confirm_identity
      end
    end

    def identity_recently_confirmed?
      confirmed_at = session[:identity_confirmed_at]
      confirmed_user_id = session[:identity_confirmed_user_id]
      confirmed_at.present? &&
        confirmed_user_id.to_i == Current.user&.id &&
        Time.zone.at(confirmed_at.to_i) >= SUDO_MODE_WINDOW.ago
    end

    def confirm_identity
      session[:identity_confirmed_at] = Time.current.to_i
      session[:identity_confirmed_user_id] = Current.user.id
    end

    def require_recent_identity_confirmation
      return if identity_recently_confirmed?

      render_error(
        "sudo_required",
        I18n.t("api.account_security.sudo_required"),
        status: :forbidden
      )
    end

    def terminate_session
      Current.session.destroy
      cookies.delete(:session_id)
    end

    def after_authentication_redirect(default:, onboarding:)
      requested_url = session.delete(:return_to_after_authenticating)
      return onboarding if Current.user && !Current.user.first_run_setup_complete?

      requested_url || default
    end
end
