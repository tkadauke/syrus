# The GET request/reset pages are served by the React SPA (SpaController)
# backed by the /api/v1/app/auth JSON endpoints; this controller remains as
# the no-JS form-POST fallback.
class PasswordsController < ApplicationController
  allow_unauthenticated_access
  rate_limit to: 10, within: 3.minutes, only: :create, if: -> { AuthRateLimit.enabled? },
             with: -> { redirect_to new_password_path, alert: I18n.t("passwords.rate_limited") }

  def create
    if user = User.find_by(email_address: params[:email_address])
      PasswordsMailer.with(locale: user.locale).reset(user).deliver_later
    end

    redirect_to new_session_path, notice: t("passwords.reset_sent")
  end

  def update
    password_params = params.permit(:password, :password_confirmation)
    result = PasswordResets::Consumer.call(token: params[:token], password_params:)

    if result.success?
      redirect_to new_session_path, notice: t("passwords.reset_success")
    else
      redirect_to edit_password_path(params[:token]), alert: t("passwords.mismatch")
    end
  rescue ActiveSupport::MessageVerifier::InvalidSignature
    redirect_to new_password_path, alert: t("passwords.token_invalid")
  end
end
